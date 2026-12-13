import SwiftUI
import UIKit
import Combine
import ImageIO
import UniformTypeIdentifiers

final class PhoneLab: ObservableObject {
    @Published var code = ""
    @Published var status = "未接続"
    @Published var connected = false
    @Published private(set) var remembered = false
    @Published private(set) var searching = false
    @Published private(set) var previewSharing = false
    let peer = LabPeer()
    @Published var sendNextDiagnostics = false
    @Published private(set) var diagnosticsTransferStatus = ""
    private var acceptedTrace: LabTraceConsent?
    private var transfer = CaptureTraceTransfer()
    private var traceOutput: (owner: CaptureTraceOwner, commit: CaptureTraceArchive.Commit, index: Int)?
    private let traceReadQueue = DispatchQueue(label: "posetrack.phone.trace-read", qos: .utility)

    func sendSealedDiagnostics(_ state: CaptureTraceOwner.State) {
        guard let consent = acceptedTrace, state.lease.takeID == consent.take else { return }
        acceptedTrace = nil
        guard state.persistence == .sealed, state.end == .finished, connected,
              let job = transfer.begin(lease: state.lease, epoch: connectionEpoch) else {
            clearTraceTransfer()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            guard let self, self.transfer.job == job, self.connectionEpoch == job.epoch else { return }
            self.clearTraceTransfer()
            self.diagnosticsTransferStatus = "端末に保存済み。Macへは未確認"
        }
        traceReadQueue.async {
            let output = Result {
                let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory,
                                                  optedIn: true, createIfMissing: false)
                return (owner, try owner.verifiedCommit(job.lease))
            }
            DispatchQueue.main.async {
                guard self.connected,
                      self.transfer.allows(job, epoch: self.connectionEpoch, phase: .readingCommit) else { return }
                guard case .success(let (owner, commit)) = output, commit.takeID == consent.take else {
                    self.clearTraceTransfer()
                    self.diagnosticsTransferStatus = "端末の観測ログを読み直せませんでした"
                    return
                }
                guard self.transfer.advance(job, epoch: self.connectionEpoch, from: .readingCommit, to: .ready(0)),
                      self.peer.offerPreparedTrace(consent: consent, chunks: commit.chunkCount) else {
                    self.clearTraceTransfer()
                    self.diagnosticsTransferStatus = "端末に保存済み。Macの受け入れを確認できませんでした"
                    return
                }
                self.traceOutput = (owner, commit, 0)
                self.diagnosticsTransferStatus = "端末に保存済み。Macの受け入れを待っています"
            }
        }
    }

    private func clearTraceTransfer() {
        transfer.clear()
        traceOutput = nil
        peer.cancelPreparedTraceSend()
    }

    func cancelDiagnosticsTransfer(_ lease: CaptureTraceOwner.Lease) {
        guard transfer.cancel(lease: lease) || acceptedTrace?.take == lease.takeID else { return }
        acceptedTrace = nil
        clearTraceTransfer()
        diagnosticsTransferStatus = "端末からの転送を停止しました。Macに保存済みのコピーは別に削除してください"
    }

    private func sendNextTracePart() {
        guard connected, let job = transfer.job, let output = traceOutput,
              transfer.advance(job, epoch: connectionEpoch, from: .ready(output.index), to: .reading(output.index)) else { return }
        let index = output.index
        traceReadQueue.async {
            let result = Result {
                if index == output.commit.chunkCount { return try JSONEncoder().encode(output.commit) }
                return try JSONEncoder().encode(output.owner.chunk(job.lease, index: index))
            }
            DispatchQueue.main.async {
                guard self.connected,
                      self.transfer.advance(job, epoch: self.connectionEpoch, from: .reading(index), to: .writing(index)) else { return }
                guard case .success(let bytes) = result,
                      self.peer.sendPreparedTrace(bytes, take: job.lease.takeID, index: index, written: { [weak self] ok in
                    guard let self, self.connected,
                          self.transfer.allows(job, epoch: self.connectionEpoch, phase: .writing(index)) else { return }
                    if ok {
                        self.transfer.advance(job, epoch: self.connectionEpoch, from: .writing(index), to: .ready(index + 1))
                        self.traceOutput = (output.owner, output.commit, index + 1)
                    } else {
                        self.clearTraceTransfer()
                        self.diagnosticsTransferStatus = "端末に保存済み。Macへは未確認"
                    }
                }) else {
                    self.clearTraceTransfer()
                    self.diagnosticsTransferStatus = "端末に保存済み。Macへは未確認"
                    return
                }
            }
        }
    }
    private var subscription: AnyCancellable?
    private let imageQueue = DispatchQueue(label:"phone.preview.jpeg",qos:.utility)
    private var previewInFlight = false
    private var previewEpoch = 0
    private var lastPreview = 0.0
    private var lastLivePose = 0.0
    private var connectionEpoch = UUID()
    private var foundMac = false
    private var foreground = false
    private var autoEnabled = true
    private var retryTicket = UUID()
    private let account = "mobile.mac"
    @Published private var activeRun: UUID?
    private var runAttempt: UUID?
    private var pendingArm: UUID?
    private var probeGate = LabDiagnosticSourceGate()
    private var activeProbe = false
    private var activeCountUp = false
    weak var diagnostics: CaptureDiagnosticsModel?
    private var stoppingAttempt: UUID?
    var preparingRecording: Bool { activeRun != nil }
    private var lastTransfer: UUID?
    private var role: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
    weak var pipeline: Pipeline? {
        didSet { subscription = pipeline?.$preview.sink { [weak self] frame in
            if let frame { self?.sendFrame(frame.image); self?.sendLivePose(frame) }
        } }
    }

    func setPreview(_ on: Bool) {
        let enabled = on && connected
        guard previewSharing != enabled else { return }
        previewSharing = enabled
        previewEpoch += 1
        peer.send(.init(kind:enabled ? "preview-on" : "preview-off"))
    }

    private func sendLivePose(_ frame:AlignedPreview) {
        guard connected, pipeline?.recording == true, let id=activeRun,
              let t=frame.captureHostS,t.isFinite,t-lastLivePose>=0.124 else { return }
        lastLivePose=t
        let points=frame.joints.filter{ LabLiveJoint.allowed.contains($0.i) }.map {
            LabLiveJoint(i:$0.i,x:$0.x,y:$0.y,v:$0.visibility,p:$0.presence)
        }.filter(\.valid)
        peer.sendLivePose(.init(kind:"live-pose",id:id,a:t,pose:points))
    }

    private func sendFrame(_ image: CGImage) {
        guard previewSharing, connected, pipeline?.recording == false, pipeline?.saving == false,
              !previewInFlight, LabClock.now - lastPreview >= 0.333 else { return }
        previewInFlight = true; lastPreview = LabClock.now
        let epoch = previewEpoch
        imageQueue.async {
            let factor = min(256.0/Double(image.width),448.0/Double(image.height),1)
            let w = max(1,Int(Double(image.width)*factor)), h = max(1,Int(Double(image.height)*factor))
            let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
            ctx?.interpolationQuality = .medium
            ctx?.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            let bytes = NSMutableData()
            var jpeg: Data?
            if let small = ctx?.makeImage(), let dest = CGImageDestinationCreateWithData(bytes,UTType.jpeg.identifier as CFString,1,nil) {
                CGImageDestinationAddImage(dest,small,[kCGImageDestinationLossyCompressionQuality:0.45] as CFDictionary)
                if CGImageDestinationFinalize(dest), bytes.length <= LabPeer.previewLimit { jpeg = bytes as Data }
            }
            DispatchQueue.main.async {
                self.previewInFlight = false
                guard self.previewEpoch == epoch, self.previewSharing, self.connected,
                      self.pipeline?.recording == false, self.pipeline?.saving == false, let jpeg else { return }
                self.peer.sendPreview(jpeg)
            }
        }
    }

    init() {
        peer.onTraceSendReady = { [weak self] in self?.sendNextTracePart() }
        peer.onTraceRejected = { [weak self] in
            guard let self else { return }
            self.clearTraceTransfer()
            self.diagnosticsTransferStatus = "端末に保存済み。Macは今回の観測ログを受け入れできませんでした"
        }
        peer.onTraceFinished = { [weak self] in
            guard let self, self.connected, let job = self.transfer.job, let output = self.traceOutput,
                  output.index == output.commit.chunkCount + 1,
                  self.transfer.allows(job, epoch: self.connectionEpoch, phase: .ready(output.index)) else { return }
            self.transfer.clear()
            self.traceOutput = nil
            self.diagnosticsTransferStatus = "Macで別コピーの保存を確認しました"
        }
        remembered = LabTrust.read(account) != nil
        peer.onReady = { [weak self] ok in
            guard let self else { return }
            let wasSearching = self.searching
            self.connectionEpoch = UUID()
            if !ok { self.handleDisconnection() }
            self.searching = false
            self.connected = ok
            if ok {
                self.code = ""
                self.remembered = LabTrust.read(self.account) != nil
                self.status = self.remembered ? "登録済みのMacに接続しました" : "接続済み · カメラ準備状態を照会できます"
            } else if self.remembered {
                self.status = "登録済みのMacを待っています"
                self.scheduleRetry()
            } else if wasSearching {
                self.status = "Macは見つかりましたが、接続確認に失敗しました。コードはそのまま再試行できます。"
            } else {
                self.status = "切断 · 録画済みデータは端末に残ります"
            }
        }
        peer.onDiscovery = { [weak self] in
            guard let self, self.searching else { return }
            self.foundMac = true
            self.status = "Macを発見 · 接続を確認中"
        }
        peer.onError = { [weak self] message in
            guard let self else { return }
            if self.searching {
                self.connectionEpoch = UUID()
                self.searching = false
                self.peer.reset()
            }
            self.status = message
            self.scheduleRetry()
        }
        peer.onMessage = { [weak self] m in self?.receive(m) }
    }
    func setForeground(_ active:Bool) {
        foreground=active
        if !active {
            probeGate.invalidateChallenges()
            if activeProbe, let id = activeRun {
                pendingArm = nil
                stoppingAttempt = runAttempt
                pipeline?.labStop(id: id, reason: LabBuildScope.countUpVerification ? .interrupted : .requested)
            }
        }
        retryTicket=UUID()
        if active {
            autoEnabled=true
            if remembered { connect() }
        } else if searching {
            connectionEpoch=UUID();searching=false;peer.reset()
        }
    }

    private func scheduleRetry() {
        guard foreground,autoEnabled,remembered,!connected else { return }
        let ticket=UUID();retryTicket=ticket
        DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self] in
            guard let self,self.retryTicket==ticket,self.foreground,self.autoEnabled else { return }
            self.connect()
        }
    }

    func forget() {
        guard pipeline?.recording != true,pipeline?.saving != true else { return }
        guard LabTrust.forget(account) else { status="接続の登録を解除できませんでした";return }
        disconnect()
        remembered=false; code="";status="Macの登録を解除しました"
    }

    func connect() {
        guard !searching,!connected,activeRun==nil else { return }
        let saved = LabTrust.read(account)
        remembered = saved != nil
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard saved != nil || (cleaned.count == 12 && cleaned.allSatisfy({ "0123456789ABCDEF".contains($0) })) else {
            status = "Macが表示した登録コードを入力してください";return
        }
        autoEnabled=true
        let attempt=UUID()
        connectionEpoch=attempt
        if saved==nil { code=cleaned }
        foundMac=false; searching=true
        status = saved == nil ? "Macを検索中。コード欄は成功するまで残ります。" : "登録済みのMacを検索中"
        peer.join(code:saved ?? cleaned,scope:role,account:account,remembered:saved != nil)
        DispatchQueue.main.asyncAfter(deadline:.now()+15) { [weak self] in
            guard let self,self.searching,self.connectionEpoch==attempt else { return }
            self.searching=false;self.connectionEpoch=UUID();self.peer.reset()
            self.status = self.remembered ? "登録済みのMacが見つかりません。Macでアプリを開いてください。" :
                (self.foundMac ? "15秒で接続が成立しませんでした。" : "該当するMacが見つかりません。登録コードと同じWi-Fiを確認してください。")
            self.scheduleRetry()
        }
    }
    private func probeConditions(_ pipeline: Pipeline) -> LabDiagnosticSourceGate.Conditions {
        .init(diagnosticsBuild: LabBuildScope.diagnostics, foreground: foreground,
              cameraReady: pipeline.ready, idle: activeRun == nil && !pipeline.recording
                && !pipeline.saving && transfer.job == nil && acceptedTrace == nil && diagnostics != nil)
    }

    private func handleDisconnection() {
        acceptedTrace = nil; clearTraceTransfer(); sendNextDiagnostics = false; pendingArm = nil
        probeGate.invalidateChallenges()
        pipeline?.setSideReleasePreparation(nil)
        if let id = activeRun {
            if activeProbe || activeCountUp {
                pipeline?.labStop(id: id, reason: LabBuildScope.countUpVerification ? .interrupted : .requested)
            }
            else { pipeline?.labCancelPreparation(id: id) }
        }
        setPreview(false)
    }
    func disconnect() {
        autoEnabled=false; retryTicket=UUID()
        connectionEpoch = UUID(); searching = false; handleDisconnection(); peer.reset(); connected = false; status = "切断 · 録画済みデータは端末に残ります"
    }
    private func receive(_ m: LabMessage) {
        guard connected else { return }
        if m.kind == "identify" { peer.send(.init(kind:"identity",code:role)); return }
        guard let pipeline, let id = m.id else { return }
        if LabBuildScope.countUpVerification,
           !["ping", "evidence-clock", "start-prepare", "start-commit", "stop", "received"].contains(m.kind) { return }
        switch m.kind {
        case "ping":
            let receipt = LabClock.now
            guard let t0 = m.a else { return }
            peer.send(.init(kind: "pong", id: id, a: t0, b: receipt, c: LabClock.now))
        case "evidence-clock":
            guard LabBuildScope.countUpVerification, peer.registeredAuthenticatedEpoch != nil,
                  m.evidenceVideoSinkVersion == EvidenceRecordingPolicy.boundedWriterVersion,
                  let sent = m.a, sent.isFinite else { return }
            let received = LabClock.now
            if activeCountUp {
                peer.send(.init(kind: "evidence-clock-reply", id: id, b: received, c: LabClock.now,
                                evidenceVideoSinkVersion: EvidenceRecordingPolicy.boundedWriterVersion))
                return
            }
            // Local storage inspection happens before the clock exchange used for the take.
            guard foreground, activeRun == nil else {
                peer.send(.init(kind: "evidence-clock-reply", id: id, b: received, c: LabClock.now, evidenceWriterReady: false,
                                evidenceVideoSinkVersion: EvidenceRecordingPolicy.boundedWriterVersion))
                return
            }
            let epoch = connectionEpoch
            pipeline.checkEvidenceWriter { [weak self] ready in
                guard let self, self.connected, self.connectionEpoch == epoch else { return }
                self.peer.send(.init(kind: "evidence-clock-reply", id: id, b: received, c: LabClock.now,
                                     evidenceWriterReady: ready && self.foreground && self.activeRun == nil,
                                     evidenceVideoSinkVersion: EvidenceRecordingPolicy.boundedWriterVersion))
            }
        case "source-readiness-query":
            let challenge = probeGate.challenge(epoch: peer.registeredAuthenticatedEpoch,
                                                conditions: probeConditions(pipeline), now: LabClock.now)
            peer.send(.init(kind: "source-readiness", id: id, sourceReadiness: .init(version: 1, slot: role,
                cameraReady: pipeline.ready, localSave: pipeline.diagnosticsArmed,
                macTransfer: sendNextDiagnostics, busy: pipeline.recording || pipeline.saving || activeRun != nil
                    || transfer.job != nil || (LabBuildScope.diagnostics && acceptedTrace != nil),
                diagnosticChallenge: challenge)))
        case "start", "start-prepare", "diagnostic-prepare":
            guard let due = m.a, activeRun == nil else { peer.send(.init(kind: "rejected", id: id)); return }
            guard (m.recordingMode == .countUpEvidence) == LabBuildScope.countUpVerification,
                  !LabBuildScope.countUpVerification || (peer.registeredAuthenticatedEpoch != nil
                    && m.evidenceVideoSinkVersion == EvidenceRecordingPolicy.boundedWriterVersion)
            else { peer.send(.init(kind: "rejected", id: id)); return }
            let isProbe = m.kind == "diagnostic-prepare"
            if m.recordingMode != nil,
               m.kind != "start-prepare" || m.tracePreparation != nil || m.diagnosticChallenge != nil || LabBuildScope.diagnostics {
                peer.send(.init(kind: "rejected", id: id)); return
            }
            let epoch = connectionEpoch
            var reservation: CaptureTraceOwner.ReservationScope?
            var makeProbePump: (() throws -> CaptureTraceSessionPump)?
            if isProbe {
                guard let registeredEpoch = peer.registeredAuthenticatedEpoch, let diagnostics,
                      let consent = probeGate.claim(m, epoch: registeredEpoch, slot: role,
                                                   conditions: probeConditions(pipeline), now: LabClock.now),
                      peer.prepareTraceSend(consent: consent) else {
                    peer.send(.init(kind: "rejected", id: id)); return
                }
                acceptedTrace = consent
                reservation = .init(session: id, take: consent.take, epoch: registeredEpoch)
                makeProbePump = { [weak self, weak diagnostics] in
                    guard let diagnostics else { throw CaptureTraceOwner.Failure.inactive }
                    return try diagnostics.makeProbePump { [weak self] in
                        guard let self, self.connectionEpoch == epoch, self.acceptedTrace == consent else { return }
                        self.acceptedTrace = nil
                        self.clearTraceTransfer()
                    }
                }
            } else if let consent = m.tracePreparation {
                let current = LabSourceReadiness(version: 1, slot: role, cameraReady: pipeline.ready,
                    localSave: pipeline.diagnosticsArmed, macTransfer: sendNextDiagnostics,
                    busy: pipeline.recording || pipeline.saving)
                guard !LabBuildScope.diagnostics, m.diagnosticChallenge == nil, transfer.job == nil,
                      current.permits(consent, session: id, slot: role), let authenticatedEpoch = peer.authenticatedResourceEpoch,
                      peer.prepareTraceSend(consent: consent) else {
                    peer.send(.init(kind: "rejected", id: id)); return
                }
                acceptedTrace = consent
                reservation = .init(session: id, take: consent.take, epoch: authenticatedEpoch)
            } else if m.diagnosticChallenge != nil {
                peer.send(.init(kind: "rejected", id: id)); return
            }
            if reservation != nil { diagnosticsTransferStatus = "録画終了後にMacへ別コピーを送ります" }
            activeRun = id
            activeProbe = isProbe
            activeCountUp = m.recordingMode != nil
            let preparedConsent = reservation == nil ? nil : acceptedTrace
            let attempt = UUID()
            runAttempt = attempt
            pendingArm = attempt
            stoppingAttempt = nil
            if !isProbe && m.recordingMode == nil { sendNextDiagnostics = false }
            let prepareRecording = {
                pipeline.labStart(id: id, due: due, requiresCommit: m.kind != "start", reservation: reservation,
                                  makeProbePump: makeProbePump, mode: m.recordingMode, accepted: { [weak self] ok in
                    guard let self, self.runAttempt == attempt, self.activeRun == id else { return }
                    let armed = ok && self.pendingArm == attempt && self.connectionEpoch == epoch && self.connected
                        && LabClock.now < due - 0.25
                    self.pendingArm = nil
                    if !armed {
                        if ok { pipeline.labStop(id: id) }
                        self.activeRun = nil
                        self.activeProbe = false
                        self.activeCountUp = false
                        self.runAttempt = nil
                        if let preparedConsent, self.acceptedTrace == preparedConsent {
                            self.acceptedTrace = nil
                            self.clearTraceTransfer()
                        }
                    }
                    guard self.connectionEpoch == epoch, self.connected else { return }
                    self.status = armed ? "Macから録画を予約しました" : "録画または観測ログの保存枠を準備できませんでした"
                    self.peer.send(.init(kind: armed ? "armed" : "rejected", id: id, tracePreparation: armed ? preparedConsent : nil,
                                         observationReserved: armed && reservation != nil ? true : nil,
                                         recordingMode: armed ? m.recordingMode : nil))
                }, completed: { [weak self] folder in
                    guard let self, self.runAttempt == attempt, self.activeRun == id else { return }
                    self.activeRun = nil
                    self.activeProbe = false
                    self.activeCountUp = false
                    self.runAttempt = nil
                    if folder == nil, let preparedConsent, self.acceptedTrace == preparedConsent {
                        self.acceptedTrace = nil
                        self.clearTraceTransfer()
                    }
                    guard self.connectionEpoch == epoch else { self.scheduleRetry();return }
                    guard let folder else {
                        self.status = "録画を完了できませんでした。書き込み済みの検証記録は残ります。"
                        self.peer.send(.init(kind: m.recordingMode == .countUpEvidence ? "evidence-storage-failed" : "failed", id: id))
                        return
                    }
                    guard self.connected else { self.status = "端末に保存済み · Mac未転送"; return }
#if POSE_COUNTUP_VERIFICATION
                    let manifest = folder.appendingPathComponent("run.json")
                    struct TimingOnly: Decodable { let capture_timing: CaptureTiming? }
                    let timing = (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode(TimingOnly.self, from: $0) }
                    if timing?.capture_timing?.evidence_storage_failure != nil {
                        self.peer.send(.init(kind: "evidence-storage-failed", id: id))
                    } else if timing?.capture_timing?.evidence_interrupted == true
                        || (self.stoppingAttempt != attempt && LabClock.now < due + EvidenceRecordingPolicy.duration) {
                        self.peer.send(.init(kind: "evidence-source-lost", id: id))
                    }
                    self.status = "端末に保存済み · 登録済みMacにコピー中"
                    self.lastTransfer = id
                    self.peer.shareEvidence(folder, run: id,
                                            includeVideo: (timing?.capture_timing?.evidence_video_fragments ?? 0) > 0) { [weak self] in
                        guard let self, self.lastTransfer == id, self.connectionEpoch == epoch else { return }
                        self.status = "Macへのコピーが一部完了しませんでした。端末にある記録は残ります。"
                        self.peer.send(.init(kind: "evidence-storage-failed", id: id))
                    }
#else
                    if m.recordingMode != nil && self.stoppingAttempt != attempt {
                        self.peer.send(.init(kind: "failed", id: id))
                    }
                    self.status = "端末に保存済み · Macに転送中"
                    self.lastTransfer = id
                    for file in ["landmarks.ndjson" , "run.json", "video.mov"] {
                        self.peer.share(folder.appendingPathComponent(file), name: id.uuidString + "-" + file)
                    }
#endif
                })
            }
            if m.recordingMode != nil {
#if POSE_LIVE_ANALYSIS
                guard let name = m.analysisView, let view = LivePoseStream.View(rawValue: name),
                      let stream = m.analysisStream, let connection = m.analysisConnection else {
                    activeRun = nil; activeCountUp = false; runAttempt = nil; pendingArm = nil
                    peer.send(.init(kind: "rejected", id: id))
                    return
                }
                let request = LivePosePipelineTap.Request(streamID: stream, recordingID: id, connectionID: connection,
                                                         view: view, startSourceSeconds: due,
                                                         requiresSideDetector: m.recordingMode == .countUp)
                pipeline.setLivePoseAnalysis(request, send: { [weak self] packet in
                    guard let self, self.activeRun == id, self.runAttempt == attempt,
                          self.connectionEpoch == epoch else { return }
                    self.peer.sendLivePoseAnalysis(packet)
                }, sendRelease: { [weak self] transition in
                    guard let self, self.activeRun == id, self.runAttempt == attempt,
                          self.connectionEpoch == epoch else { return }
                    self.peer.sendSideReleaseAnalysis(transition)
                }, sideUnavailable: { [weak self] in
                    guard let self, self.activeRun == id, self.runAttempt == attempt else { return }
                    self.peer.send(.init(kind: "countup-side-unavailable", id: id))
                }, completed: { [weak self] ready in
                    guard let self, self.activeRun == id, self.runAttempt == attempt, self.pendingArm == attempt,
                          self.connectionEpoch == epoch else {
                        pipeline.setLivePoseAnalysis(nil, send: { _ in }, completed: { _ in })
                        return
                    }
                    guard ready || m.recordingMode == .countUpEvidence else {
                        self.activeRun = nil; self.activeCountUp = false; self.runAttempt = nil; self.pendingArm = nil
                        self.peer.send(.init(kind: view == .side ? "countup-side-unavailable" : "rejected", id: id))
                        return
                    }
                    prepareRecording()
                })
#else
                activeRun = nil; activeCountUp = false; runAttempt = nil; pendingArm = nil
                peer.send(.init(kind: "rejected", id: id))
#endif
            } else {
                prepareRecording()
            }
        case "start-commit":
            let epoch = connectionEpoch
            guard activeRun == id, let attempt = runAttempt, pendingArm == nil, stoppingAttempt != attempt else {
                peer.send(.init(kind: "rejected", id: id)); return
            }
            pipeline.labCommit(id:id) { [weak self] ok in
                guard let self, self.connectionEpoch == epoch, self.activeRun == id,
                      self.runAttempt == attempt, self.stoppingAttempt != attempt else { return }
                self.peer.send(.init(kind:ok ? "committed" : "rejected",id:id))
            }
        case "stop":
            if activeRun == id { pendingArm = nil; stoppingAttempt = runAttempt }
            pipeline.labStop(id: id)
        case "received":
            guard id == lastTransfer else { return }
            lastTransfer = nil
            status = "Macで3ファイルの受信を確認"
        default: break
        }
    }
}

struct PhoneLabView: View {
    @ObservedObject var lab: PhoneLab
    @ObservedObject var pipeline: Pipeline
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("近距離テスト") {
                    Text("同じWi-FiのMacに、録画の開始・停止を許可します。撮影を明示的に開始済みの場合だけ動作し、この接続で撮影した記録だけMacに送ります。")
                    if pipeline.ready { Text("この端末のカメラ準備済み") }
                    else { Button("カメラを開始") { pipeline.start() } }
                    if let supported = pipeline.multitaskingCamera {
                        Text(supported ? "iPadのマルチタスク撮影：対応。採点アプリとの実動作は要確認。" : "iPadのマルチタスク撮影：非対応。この端末はカメラ画面を前面に。")
                            .font(.footnote)
                    }
                    if !lab.remembered {
                        TextField("Macの12文字コード", text: $lab.code).textInputAutocapitalization(.characters).autocorrectionDisabled().disabled(lab.searching || lab.connected)
                    }
                    Button(lab.searching ? "検索中…" : (lab.remembered ? "登録済みのMacに接続" : "このMacを登録")) { lab.connect() }
                        .disabled(pipeline.recording || pipeline.saving || lab.connected || lab.searching)
                    if lab.remembered {
                        Button("このMacの登録を解除",role:.destructive) { lab.forget() }.disabled(pipeline.recording || pipeline.saving)
                    }
                    Toggle("確認用映像をMacに共有",isOn:Binding(get:{ lab.previewSharing },set:{ lab.setPreview($0) }))
                        .disabled(!lab.connected || !pipeline.ready)
                    Text("低フレームレートの構図確認用です。録画・保存中は一時停止します。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(lab.searching ? "検索を中止" : "切断",role:.destructive) { lab.disconnect() }.disabled(!lab.searching && !lab.connected)
                    if LabBuildScope.countUpVerification {
                        Text("この端末を準備したら、登録済みMacで「1ゲームを記録して照合」を選びます。")
                            .font(.footnote)
                    } else if LabBuildScope.diagnostics {
                        Text("この端末を準備したら、登録済みのMacで「4秒テストを開始」を選べます。選んだ1回だけ、録画と観測ログを端末とMacに保存します。")
                            .font(.footnote)
                    } else {
                        Toggle("次の録画の観測ログをこのMacにも保存", isOn: $lab.sendNextDiagnostics)
                            .disabled(!lab.connected || !pipeline.diagnosticsArmed || pipeline.recording || pipeline.saving || lab.preparingRecording)
                        Text("端末側のローカル保存も有効にしてください。Macで受け入れを許可した次の録画だけが対象です。")
                            .font(.footnote)
                    }
                    if !lab.diagnosticsTransferStatus.isEmpty { Text(lab.diagnosticsTransferStatus).font(.footnote) }
                    Text(lab.status)
                }
            }.navigationTitle("Mac連携（検証）")
                .toolbar { ToolbarItem(placement:.cancellationAction) { Button("閉じる") { dismiss() } } }
        }
    }
}
