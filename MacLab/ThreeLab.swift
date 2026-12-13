import AVFoundation
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

final class ThreeControl: ObservableObject {
    @Published private(set) var remembered = Set<LabSlot>()
    @Published private(set) var loadingRegistration = true
    @Published private(set) var codes: [LabSlot: String] = [:]
    @Published private(set) var connected = Set<LabSlot>()
    @Published private(set) var clocks: [LabSlot: Estimate] = [:]
    @Published private(set) var images: [LabSlot: CGImage] = [:]
    @Published private(set) var state: ThreeRun?
    @Published private(set) var directory: URL?
    @Published private(set) var livePoseReceipts = 0
    private var liveOrigin:Double?
    private var liveSamples: [LabSlot:[BoardLiveSample]] = [:]
    @Published private(set) var cameraReady = false
    @Published private(set) var cameraBusy = false
    @Published private(set) var boardSetup:BoardSetupSnapshot?
    private var boardSetupCameraID:String?
    @Published private(set) var status = "盤面カメラと2台の端末を準備してください"
    @Published private(set) var received = Set<String>()
#if POSE_TRACE_RECEIVER
    @Published var saveNextDiagnostics = false
    @Published private(set) var readinessGeneration = 0
    private var sourceReadiness = LabSourceReadinessGate()
    private var expectedTraceConsents: [LabSlot: LabTraceConsent] = [:]

    private var sourcesReady: Bool {
        LabSlot.allCases.allSatisfy { slot in
            guard connected.contains(slot), let epoch = peers[slot]?.authenticatedResourceEpoch else { return false }
            return sourceReadiness.snapshot(slot: slot.rawValue, epoch: epoch, now: LabClock.now)?.ready == true
        }
    }
    private var diagnosticChallenges: [LabSlot: UUID] {
        guard LabBuildScope.diagnostics else { return [:] }
        return Dictionary(uniqueKeysWithValues: LabSlot.allCases.compactMap { slot in
            guard connected.contains(slot), let epoch = peers[slot]?.registeredAuthenticatedEpoch,
                  let reply = sourceReadiness.snapshot(slot: slot.rawValue, epoch: epoch, now: LabClock.now),
                  reply.cameraReady, !reply.busy, let challenge = reply.diagnosticChallenge else { return nil }
            return (slot, challenge)
        })
    }
    func sourceReadinessDescription(_ slot: LabSlot) -> String {
        guard connected.contains(slot), let epoch = peers[slot]?.authenticatedResourceEpoch,
              let value = sourceReadiness.snapshot(slot: slot.rawValue, epoch: epoch, now: LabClock.now)
        else { return slot.title + "：端末の準備応答を待っています" }
        if !value.cameraReady { return slot.title + "：端末でカメラを開始してください" }
        if value.busy { return slot.title + "：録画・保存の完了を待っています" }
        if value.diagnosticChallenge != nil { return slot.title + "：準備済み" }
        return slot.title + "：検証版を前面に表示してください。旧版は更新が必要です"
    }
    private func pollSourceReadiness() {
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.pollSourceReadiness() } }
        readinessGeneration += 1
        guard state == nil else { return }
        for slot in connected {
            guard let peer = peers[slot], let epoch = peer.authenticatedResourceEpoch else { continue }
            let nonce = sourceReadiness.query(slot: slot.rawValue, epoch: epoch, now: LabClock.now)
            peer.send(.init(kind: "source-readiness-query", id: nonce))
        }
    }
    @Published var iPadFrontView = true
    @Published private(set) var diagnosticsCopies: [CaptureTraceOwner.State] = []
    @Published private(set) var diagnosticsStatus = ""
    private var cleanedStages = false

    private func prepareDiagnostics(id: UUID, isProbe: Bool) -> [LabSlot: LabTraceConsent] {
        if !isProbe { saveNextDiagnostics = false }
        var prepared: [LabSlot: LabTraceConsent] = [:]
        do {
            let support = LabBuildScope.applicationSupportDirectory
            let owner = try CaptureTraceOwner(applicationSupport: support, optedIn: true)
            var staging = support.appendingPathComponent("PoseTrackTraceInbox", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let root = try staging.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard root.isDirectory == true, root.isSymbolicLink != true else { throw CaptureTraceOwner.Failure.invalidRoot }
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            try staging.setResourceValues(excluded)
            guard try staging.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
            else { throw CaptureTraceOwner.Failure.invalidRoot }
            if !cleanedStages {
                _ = try CaptureTracePrivateStage.discardUnpublishedAfterRestart(in: staging)
                cleanedStages = true
            }
            for slot in LabSlot.allCases {
                let front = (slot == .tablet) == (isProbe || iPadFrontView)
                let consent = LabTraceConsent(session: id, take: UUID(), slot: slot.rawValue, view: front ? "front" : "side")
                if peers[slot]?.prepareTraceInbox(consent: consent, privateParent: staging, owner: owner) == true {
                    prepared[slot] = consent
                }
            }
            diagnosticsStatus = prepared.isEmpty ? "Macの受け入れを準備できませんでした" : "今回の観測ログの受け入れを準備しました"
        } catch { diagnosticsStatus = "Macの私有保存先を準備できませんでした" }
        return prepared
    }

    func loadDiagnosticsCopies() {
        do {
            let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory, optedIn: true, createIfMissing: false)
            diagnosticsCopies = try owner.retained().filter { $0.persistence == .sealed }
        } catch CaptureTraceOwner.Failure.missingSession {
            diagnosticsCopies = []
        } catch { diagnosticsStatus = "Macの保存済み観測ログを確認できませんでした" }
    }

    func discardDiagnosticsCopy(_ state: CaptureTraceOwner.State) {
        guard self.state == nil else { return }
        do {
            let owner = try CaptureTraceOwner(applicationSupport: LabBuildScope.applicationSupportDirectory, optedIn: true, createIfMissing: false)
            try owner.discard(state.lease)
            diagnosticsStatus = "Macのコピーを削除しました。端末のコピーは残ります"
            loadDiagnosticsCopies()
        } catch { diagnosticsStatus = "Macのコピーを削除できませんでした" }
    }
#endif
    private(set) var devices = [AVCaptureDevice]()
    let recorder = MacRecorder()
    let countUp = CountUpCaptureController()
    private var isCountUp: Bool { countUp.session != nil }
    private var isEvidence: Bool { evidenceCapture != nil }
    private var isGameRecording: Bool { isCountUp || isEvidence }
    @Published private(set) var evidenceStatus = ""
    private var evidenceCapture: CountUpEvidence.Capture?
    private var evidenceComposition: CountUpEvidence.Composition?
    private var evidenceProbes = CountUpEvidence.ClockLedger()
    private var evidenceRequests: [UUID: (slot: LabSlot, epoch: UUID, sent: Double)] = [:]
    private var evidenceCheck: UUID?
    private var evidenceEnd: CountUpEvidence.End = .operatorStop
    private var evidenceSideCandidates = 0
    private var countUpAcquisition: CountUpAcquisition?
    private var analysisRoutes: [LabSlot: CountUpAcquisition.PoseRoute] = [:]

    @discardableResult
    func installCountUpSources(_ setup: CountUpAcquisition.Setup) -> CountUpAcquisition? {
        guard !LabBuildScope.diagnostics, state == nil else { return nil }
        let acquisition = CountUpAcquisition(setup: setup, feed: recorder.boardFeed, history: countUp.history)
        countUpAcquisition = acquisition
        installCountUpAdapters(acquisition.adapters())
        return acquisition
    }

    func installCountUpAdapters(_ adapters: CountUpLiveAdapters) {
        guard !LabBuildScope.diagnostics, state == nil else { return }
        countUp.install(adapters)
    }

    func verifyCountUp() {
        let ready = commonCaptureReady && boardSetup != nil && boardSetupCameraID == selectedCameraID
#if POSE_TRACE_RECEIVER
        let front: LabSlot = iPadFrontView ? .tablet : .phone
        let side: LabSlot = iPadFrontView ? .phone : .tablet
        countUp.verify(commonReady: ready, front: peers[front]?.authenticatedResourceEpoch,
                       side: peers[side]?.authenticatedResourceEpoch)
#else
        countUp.verify(commonReady: false, front: nil, side: nil)
#endif
    }
    private let peers = Dictionary(uniqueKeysWithValues: LabSlot.allCases.map { ($0, LabPeer()) })
    private let trustReader=DispatchQueue(label:"three-lab.keychain")
    private var rememberedKeys:[LabSlot:String] = [:]
    private var pings: [LabSlot: [UUID: Double]] = [:]
    private var preview = Set<LabSlot>()
    private var imageGeneration: [LabSlot: UUID] = [:]
    private var offered = Set<LabSlot>()
    private var syncGeneration: [LabSlot: UUID] = [:]
    private var selectedCameraID = ""
    private var recording = false
    private var stopping = false
    private var awaitingMac: URL?
    private var sequence = UUID()

    struct Estimate: Encodable {
        let remote_minus_mac_s: Double
        let best_rtt_s: Double
        let probe_host_s: Double
    }
    struct Manifest: Encodable {
        let schema_version = 2
        let session_id: UUID
        let mac_requested_start_host_s: Double
        let clocks: [String: Estimate]
        let board_camera: String
        let board_calibration: BoardSetupSnapshot?
        let capture_purpose: String?
        let diagnostic_duration_s: Double?
    }

    private var commonCaptureReady: Bool {
        state == nil && cameraReady && awaitingMac == nil && clocks.count == 2 && connected.count == 2
    }
    var canStart: Bool {
#if POSE_TRACE_RECEIVER
        if !LabBuildScope.diagnostics && saveNextDiagnostics && !sourcesReady { return false }
#endif
        return ThreeCapturePurpose.measurement.mayStart(commonReady: commonCaptureReady,
            boardReady: boardSetup != nil && boardSetupCameraID == selectedCameraID,
            diagnosticsBuild: LabBuildScope.diagnostics, macObservationOptIn: false)
    }
#if POSE_TRACE_RECEIVER
    var canStartDiagnostics: Bool {
        ThreeCapturePurpose.observationDiagnostics.mayStart(commonReady: commonCaptureReady,
            boardReady: false, diagnosticsBuild: LabBuildScope.diagnostics,
            macObservationOptIn: true, sourcesReady: diagnosticChallenges.count == LabSlot.allCases.count)
    }
#endif
    var canStop: Bool { state != nil && !stopping }

    init() {
        countUp.onStop = { [weak self] in self?.stop(reason: $0) }
        countUp.onDrain = { [weak self] in self?.completeIfReady() }
        refreshDevices()
        for (slot, peer) in peers {
            peer.onReady = { [weak self, weak peer] ready in
                guard let self else { return }
                self.connected.remove(slot); self.clocks.removeValue(forKey: slot)
                self.pings.removeValue(forKey: slot); self.preview.remove(slot); self.images.removeValue(forKey: slot)
                if ready {
                    if self.rememberedKeys[slot] != nil {
                        peer?.send(.init(kind:"identify"))
                    } else {
                        let account=self.trustAccount(slot)
                        self.trustReader.async { [weak self,weak peer] in
                            let key=LabTrust.read(account)
                            DispatchQueue.main.async {
                                guard let self,let peer,peer.isAuthenticated,let key else { return }
                                self.rememberedKeys[slot]=key;self.remembered.insert(slot)
                                peer.send(.init(kind:"identify"))
                            }
                        }
                    }
                } else {
#if POSE_TRACE_RECEIVER
                    self.sourceReadiness.invalidate(slot.rawValue)
#endif
                    self.codes.removeValue(forKey: slot)
                    if self.state != nil { self.stop(reason: .sourceFailed) }
                    self.status = slot.title + "との接続が切れました。端末の保存は独立しています。"
                    if self.remembered.contains(slot) { self.waitForRemembered(slot) }
                }
            }
            peer.onMessage = { [weak self] in self?.message($0, from: slot) }
#if POSE_LIVE_ANALYSIS
            peer.onLivePoseAnalysis = { [weak self] packet, time in
                guard let self, self.isGameRecording, self.connected.contains(slot), let route = self.analysisRoutes[slot],
                      route.connection == self.peers[slot]?.authenticatedResourceEpoch else { return }
                if self.isEvidence {
                    let stream: UUID
                    switch packet {
                    case .setup(let header):
                        guard header.recordingID == self.state?.id, header.connectionID == route.connection,
                              header.view == route.view else { return }
                        stream = header.streamID
                    case .frame(let frame): stream = frame.streamID
                    }
                    guard stream == route.stream, let payload = LivePoseStream.encode(packet) else { return }
                    self.appendEvidence(.init(kind: .posePacket, macSeconds: time, slot: slot.rawValue, payload: payload))
                } else {
                    self.countUpAcquisition?.ingest(packet, route: route, arrivedAt: time)
                }
            }
            peer.onSideReleaseAnalysis = { [weak self] transition, time in
                guard let self, self.isGameRecording, self.connected.contains(slot), let route = self.analysisRoutes[slot],
                      route.view == .side, route.connection == self.peers[slot]?.authenticatedResourceEpoch else { return }
                if self.isEvidence {
                    guard transition.recordingID == self.state?.id, transition.streamID == route.stream,
                          transition.connectionID == route.connection,
                          let payload = SideReleaseDetector.Transport.encode(transition) else { return }
                    self.evidenceSideCandidates += 1
                    self.appendEvidence(.init(kind: .sideRelease, macSeconds: time, slot: slot.rawValue, payload: payload))
                } else {
                    self.countUpAcquisition?.ingestRelease(transition, route: route, arrivedAt: time)
                }
            }
#endif
            peer.onPreview = { [weak self] in self?.picture($0, from: slot) }
            peer.onFile = { [weak self] in self?.file($0, at: $1, from: slot) }
#if POSE_COUNTUP_VERIFICATION
            peer.onEvidenceFailure = { [weak self] id in self?.evidenceStorageFailed(id: id) }
#endif
#if POSE_TRACE_RECEIVER
            peer.onTraceStored = { [weak self] in
                self?.diagnosticsStatus = slot.title + "の観測ログをMacに保存しました"
                self?.loadDiagnosticsCopies()
            }
#endif
            peer.onError = { [weak self] in self?.status = slot.title + "： " + $0 }
        }
        trustReader.async { [weak self] in
            let cached=Dictionary(uniqueKeysWithValues:LabSlot.allCases.compactMap { slot -> (LabSlot,String)? in
                LabTrust.read("mac."+slot.rawValue).map { (slot,$0) }
            })
            DispatchQueue.main.async {
                guard let self else { return }
                self.rememberedKeys=cached
                self.loadingRegistration=false
                for slot in LabSlot.allCases { self.waitForRemembered(slot) }
            }
        }
        recorder.onReady = { [weak self] ready in
            self?.cameraBusy = false; self?.cameraReady = ready
            if !ready {
                self?.invalidateBoardSetup()
                self?.status = "選択したカメラを開始できません。接続・権限を確認してください。"
            }
        }
        recorder.onFileFinish = { [weak self] url, ok in
            guard let self, self.awaitingMac == url else { return }
            self.awaitingMac = nil
            guard self.state != nil else { return }
            self.state?.macSaved = ok
            if ok {
                if self.isGameRecording && !self.stopping {
                    if let plan = self.evidenceCapture?.plan, LabClock.now >= plan.scheduledStartMacSeconds + EvidenceRecordingPolicy.duration {
                        self.evidenceEnd = .durationLimit
                        self.stop()
                    } else { self.stop(reason: .captureFailed) }
                }
                self.completeIfReady()
            }
            else { self.stop(reason: .captureFailed); self.status = "Mac保存に失敗。モバイルの保存済みデータは残ります。" }
        }
        recorder.onEvidenceStorageFailure = { [weak self] url in
            guard let self, self.awaitingMac == url, let id = self.state?.id else { return }
            self.evidenceStorageFailed(id: id)
        }
#if POSE_TRACE_RECEIVER
        if !LabBuildScope.countUpVerification { pollSourceReadiness() }
#endif
    }

    func refreshDevices() { devices = MacRecorder.availableDevices() }
    func prepareCamera(_ id: String) {
        guard state == nil, !cameraBusy, awaitingMac == nil, !id.isEmpty,
              !(cameraReady && selectedCameraID == id) else { return }
        invalidateBoardSetup()
        selectedCameraID = id; cameraReady = false; cameraBusy = true
        recorder.prepare(deviceID: id)
    }

    func canCalibrate(_ cameraID:String) -> Bool {
        state == nil && cameraReady && !cameraBusy && selectedCameraID == cameraID
    }
    func acceptBoardSetup(_ setup:BoardSetupSnapshot, cameraID:String) {
        guard canCalibrate(cameraID) else { return }
        boardSetup=setup; boardSetupCameraID=cameraID
        status="盤面補正を確認しました。3台の録画を開始できます。"
    }
    func invalidateBoardSetup() {
        guard state==nil else { return }
        boardSetup=nil;boardSetupCameraID=nil
    }

    private func trustAccount(_ slot:LabSlot) -> String { "mac." + slot.rawValue }

    private func waitForRemembered(_ slot:LabSlot) {
        guard let key=rememberedKeys[slot],let peer=peers[slot] else { return }
        remembered.insert(slot)
        peer.host(code:key,scope:slot.rawValue,account:trustAccount(slot),remembered:true)
    }

    func forget(_ slot:LabSlot) {
        guard state==nil, remembered.contains(slot), LabTrust.forget(trustAccount(slot)) else { return }
        peers[slot]?.reset()
        rememberedKeys.removeValue(forKey:slot); remembered.remove(slot); codes.removeValue(forKey:slot)
        connected.remove(slot); clocks.removeValue(forKey:slot); pings.removeValue(forKey:slot)
        preview.remove(slot); images.removeValue(forKey:slot)
        status = slot.title + "の登録を解除しました。端末側でも保存したMacを解除できます。"
    }

    func pair(_ slot: LabSlot) {
        guard state == nil,!loadingRegistration,!remembered.contains(slot),let peer=peers[slot] else { return }
        connected.remove(slot); clocks.removeValue(forKey: slot); pings.removeValue(forKey: slot)
        preview.remove(slot); images.removeValue(forKey: slot)
        var code: String
        repeat { code = (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined() }
        while codes.values.contains(code)
        codes[slot] = code
        peer.host(code:code,scope:slot.rawValue,account:trustAccount(slot))
        let issued=code
        DispatchQueue.main.asyncAfter(deadline:.now()+90) { [weak self,weak peer] in
            guard let self,self.codes[slot]==issued,!self.connected.contains(slot),!self.remembered.contains(slot) else { return }
            self.codes.removeValue(forKey:slot); peer?.reset()
            self.status = slot.title + "の登録コードが期限切れです。"
        }
    }

    func sync() { for slot in connected { sync(slot) } }
    private func sync(_ slot: LabSlot) {
        guard state == nil, connected.contains(slot) else { return }
        clocks.removeValue(forKey: slot)
        let ids = (0..<5).map { _ in UUID() }
        let generation = UUID()
        syncGeneration[slot] = generation
        pings[slot] = [:]
        for (index,id) in ids.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index)*0.11) {
                guard self.connected.contains(slot), self.syncGeneration[slot] == generation else { return }
                let now = LabClock.now
                self.pings[slot]?[id] = now
                self.peers[slot]?.send(.init(kind:"ping",id:id,a:now))
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.5) {
            guard self.syncGeneration[slot] == generation else { return }
            self.syncGeneration.removeValue(forKey:slot)
            self.pings.removeValue(forKey:slot)
        }
    }

    private func message(_ m: LabMessage, from slot: LabSlot) {
        if m.kind == "identity" {
            guard !connected.contains(slot), remembered.contains(slot) else { return }
            codes.removeValue(forKey: slot)
            guard m.code == slot.rawValue else {
                peers[slot]?.reset()
                status = slot.title + "と異なる端末です。新しい接続コードでやり直してください。"
                return
            }
            connected.insert(slot); sync(slot); return
        }
        guard connected.contains(slot) else { return }
        if m.kind == "preview-on" { preview.insert(slot); return }
        if m.kind == "preview-off" { preview.remove(slot); images.removeValue(forKey:slot); return }
        guard let id = m.id else { return }
        if m.kind == "live-pose" {
            guard let run=state,run.id==id,run.fullyConfirmed,recording,!stopping,
                  let remote=m.a,let clock=clocks[slot],let packet=m.pose,
                  packet.count<=6,Set(packet.map(\.i)).count==packet.count,packet.allSatisfy(\.valid) else { return }
            let at=remote-clock.remote_minus_mac_s
            let now=LabClock.now
            guard at.isFinite,at >= run.due-0.2, at <= now+0.25, at >= now-1,
                  at > (liveSamples[slot]?.last?.macS ?? -.infinity) else { return }
            let joints=packet.map { BoardPoseJoint(i:$0.i,x:Double($0.x),y:Double($0.y),z:0,
                visibility:$0.v.map(Double.init),presence:$0.p.map(Double.init)) }
            liveSamples[slot,default:[]].append(.init(macS:at,joints:joints))
            if liveSamples[slot,default:[]].count>300 { liveSamples[slot]?.removeFirst() }
            livePoseReceipts += 1
            return
        }
        if m.kind == "evidence-clock-reply" {
            receiveEvidenceClock(m, id: id, slot: slot)
            return
        }
        if m.kind == "pong", let t0 = pings[slot]?.removeValue(forKey:id), let b = m.b, let c = m.c,
           state == nil {
            let now = LabClock.now
            if let e = LabClock.estimate(t0,b,c,now), e.rtt < (clocks[slot]?.best_rtt_s ?? .infinity) {
                clocks[slot] = .init(remote_minus_mac_s:e.offset,best_rtt_s:e.rtt,probe_host_s:(t0+now)/2)
            }
            return
        }
#if POSE_TRACE_RECEIVER
        if m.kind == "source-readiness", state == nil, let value = m.sourceReadiness,
           let epoch = peers[slot]?.authenticatedResourceEpoch {
            if sourceReadiness.accept(value, nonce: id, slot: slot.rawValue, epoch: epoch, now: LabClock.now) {
                readinessGeneration += 1
            }
            return
        }
#endif
        guard state?.id == id else { return }
        if m.kind == "evidence-source-lost", isEvidence {
            if evidenceEnd != .storageFailed { evidenceEnd = .sourceLost }
            stop(reason: .sourceFailed)
            return
        }
        if m.kind == "evidence-storage-failed" {
            evidenceStorageFailed(id: id)
            return
        }
        if m.kind == "armed", offered.contains(slot) {
            let expected: LabRecordingMode? = isEvidence ? .countUpEvidence : isCountUp ? .countUp : nil
            if m.recordingMode != expected {
                abort(slot.title + "が今回の収録モードに対応していません。")
                return
            }
#if POSE_TRACE_RECEIVER
            if let expected = expectedTraceConsents[slot], !expected.acceptsReservedArm(m, session: id, slot: slot.rawValue) {
                abort(slot.title + "の今回の観測保存枠を確認できず中止しました"); return
            }
#endif
            state?.arm(slot, id: id)
        }
        if m.kind == "committed" { state?.confirm(slot, id:id) }
        if m.kind == "countup-side-unavailable", isCountUp, analysisRoutes[slot]?.view == .side {
            stop(reason: .sourceFailed)
            status = "側面の背景・探索範囲・撮影条件を確認できませんでした。"
            return
        }
        if m.kind == "rejected" || m.kind == "failed" {
            if !recording { abort("準備できない端末があるため開始しませんでした") }
            else { stop(reason: .captureFailed); status = slot.title + "が収録を完了できませんでした。保存できたファイルは残します。" }
        }
    }

    func livePose(near impactS:Double) -> [BoardPoseLink] {
        guard impactS.isFinite,let origin=liveOrigin else { return [] }
        return LabSlot.allCases.flatMap { slot in
            (liveSamples[slot] ?? []).filter { impactS-$0.macS >= 0 && impactS-$0.macS <= 0.85 }.map {
                .init(device:slot.rawValue,estimatedMacTimeS:$0.macS,
                      millisecondsBeforeImpact:(impactS-$0.macS)*1000,frame:.init(
                        t_ms:Int((($0.macS-origin)*1000).rounded()),joints:$0.joints))
            }
        }
    }

    func begin(cameraID: String) {
        begin(cameraID: cameraID, purpose: .measurement)
    }

    func beginCountUp(cameraID: String) {
        verifyCountUp()
        begin(cameraID: cameraID, purpose: .countUp)
    }

#if POSE_TRACE_RECEIVER
    func startDiagnosticProbe(cameraID: String) {
        begin(cameraID: cameraID, purpose: .observationDiagnostics)
    }
#endif

    private func begin(cameraID: String, purpose: ThreeCapturePurpose) {
        let isProbe = purpose == .observationDiagnostics
        let evidenceMode = purpose == .countUpEvidence
        let runClocks = evidenceMode ? evidenceWriterClocks() : clocks
#if POSE_TRACE_RECEIVER
        let challenges = isProbe ? diagnosticChallenges : [:]
        let macOptIn = isProbe || (purpose == .measurement && !LabBuildScope.diagnostics && saveNextDiagnostics)
        let sourcesConfirmed = isProbe ? challenges.count == LabSlot.allCases.count : sourcesReady
#else
        let challenges: [LabSlot: UUID] = [:]
        let macOptIn = false
        let sourcesConfirmed = false
#endif
        guard evidenceMode == LabBuildScope.countUpVerification, cameraID == selectedCameraID,
              (!macOptIn || sourcesConfirmed),
              purpose.mayStart(commonReady: evidenceMode
                ? state == nil && cameraReady && awaitingMac == nil && runClocks.count == 2 && connected.count == 2
                : commonCaptureReady,
                boardReady: boardSetup != nil && boardSetupCameraID == selectedCameraID,
                diagnosticsBuild: LabBuildScope.diagnostics, macObservationOptIn: macOptIn,
                sourcesReady: sourcesConfirmed, countUpReady: evidenceMode ? evidenceComposition?.ready == true : countUp.ready) else {
            status = "収録の準備が揃っていません。カメラと端末の接続・準備状態を確認してください。";return
        }
        let id = UUID(), due = LabClock.now + 4.3
        let mode: LabRecordingMode? = evidenceMode ? .countUpEvidence : purpose == .countUp ? .countUp : nil
        let recordingRoot = purpose.recordingRoot(documents: LabBuildScope.documentsDirectory,
            applicationSupport: LabBuildScope.applicationSupportDirectory)
        let folder = recordingRoot.appendingPathComponent(id.uuidString)
        let manifest = Manifest(session_id:id,mac_requested_start_host_s:due,
            clocks: Dictionary(uniqueKeysWithValues:runClocks.map { ($0.key.rawValue,$0.value) }),
            board_camera: devices.first(where: { $0.uniqueID == cameraID })?.localizedName ?? "selected",
            board_calibration: purpose == .observationDiagnostics ? nil : boardSetup,
            capture_purpose: purpose == .measurement ? nil : purpose.rawValue,
            diagnostic_duration_s: purpose.automaticStopSeconds)
        do {
            if purpose == .observationDiagnostics {
                try DiagnosticsProbeStorage.prepare(root: recordingRoot)
            }
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            let manifestData = try encoder.encode(manifest)
            if evidenceMode && manifestData.count > EvidenceRecordingPolicy.manifestBytes {
                throw EvidenceRecordingPolicy.StorageFailure.manifestBudget
            }
            try manifestData.write(to:folder.appendingPathComponent("three-sync-request.json"),options:.atomic)
            if mode == .countUp { try countUp.prepareRun(id: id, due: due) }
            if mode == .countUpEvidence, let composition = evidenceComposition {
                let scope = CountUpEvidence.Plan(schemaVersion: 1, id: id, composition: composition,
                    scheduledStartMacSeconds: due, expectedThrows: CountUpCore.throwCount, epochs: evidenceEpochs())
                evidenceCapture = try .init(plan: scope, archive: .init(folder: folder), ledger: evidenceProbes,
                                            checkedAt: LabClock.now)
                evidenceSideCandidates = 0
                evidenceEnd = .operatorStop
            }
        } catch { status = "収録フォルダを作成できませんでした"; return }
        liveSamples=[:];livePoseReceipts=0;liveOrigin=due
        state = .init(id:id,due:due); directory = folder; images = [:]; received = []; offered = []
        sequence = id; stopping = false; recording = false
#if POSE_TRACE_RECEIVER
        let diagnostics = macOptIn ? prepareDiagnostics(id: id, isProbe: isProbe) : [:]
        expectedTraceConsents = diagnostics
#else
        let diagnostics: [LabSlot: LabTraceConsent] = [:]
#endif
        if macOptIn && Set(diagnostics.keys) != Set(LabSlot.allCases) {
            abort("両端末の観測ログ受け入れを準備できず、録画は開始しませんでした")
            return
        }
        for slot in LabSlot.allCases {
            if mode != nil {
#if POSE_TRACE_RECEIVER
                guard let connection = peers[slot]?.authenticatedResourceEpoch else {
                    abort("姿勢の接続区間を確認できませんでした。")
                    return
                }
                let front = evidenceMode ? slot.rawValue == evidenceComposition?.front : (slot == .tablet) == iPadFrontView
                analysisRoutes[slot] = .init(stream: UUID(), view: front ? .front : .side, connection: connection)
#else
                abort("姿勢の接続区間を確認できませんでした。")
                return
#endif
            }
#if POSE_COUNTUP_VERIFICATION
            guard peers[slot]?.prepareEvidenceReceive(run: id, folder: folder) == true else {
                abort(slot.title + "の検証用コピー先を準備できませんでした")
                return
            }
#endif
            let route = analysisRoutes[slot]
            guard let clock = runClocks[slot],
                  peers[slot]?.send(.init(kind: isProbe ? "diagnostic-prepare" : "start-prepare", id: id,
                    a: due + clock.remote_minus_mac_s, tracePreparation: diagnostics[slot],
                    recordingMode: mode, analysisView: route?.view.rawValue, analysisStream: route?.stream,
                    analysisConnection: route?.connection, diagnosticChallenge: challenges[slot],
                    evidenceVideoSinkVersion: evidenceMode ? EvidenceRecordingPolicy.boundedWriterVersion : nil)) == true
            else { abort("準備指示を送れなかったため中止"); return }
            offered.insert(slot)
            if mode == .countUp { peers[slot]?.countUpMediaRun = id }
        }
        let movie = folder.appendingPathComponent("mac.mov")
        recorder.prepareRecording(at: movie, requestedStart: due, diagnosticDuration: purpose.automaticStopSeconds, mode: mode) { [weak self] ok in
            guard let self else { return }
            guard self.state?.id == id else { self.recorder.cancelPreparation(at: movie); return }
            if ok { self.state?.macPrepared = true }
            else { self.abort("Macの保存準備ができないため開始しませんでした") }
        }
        status = "Macと両端末の収録準備を待っています"
        DispatchQueue.main.asyncAfter(deadline:.now()+max(0,due-LabClock.now-0.8)) {
            guard self.state?.id == id, !self.stopping else { return }
            guard self.state?.commit(now:LabClock.now,connected:self.connected) == true else {
                self.abort("Macまたは端末の準備が揃わなかったため収録しませんでした"); return
            }
            for slot in LabSlot.allCases {
                guard self.peers[slot]?.send(.init(kind:"start-commit",id:id)) == true else {
                    self.abort("開始指示を送れなかったため中止。保存済みの端末データは残ります。"); return
                }
            }
            self.status = "開始指示を送りました。両端末の受領確認を待っています"
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+max(0,due-LabClock.now)) {
            guard self.state?.id == id, !self.stopping else { return }
            guard self.state?.fullyConfirmed == true else { self.abort("開始確認が揃わずMacは録画しませんでした。端末の履歴は独立しています。"); return }
            self.recording = true
            let movie = folder.appendingPathComponent("mac.mov")
            self.awaitingMac = movie
            self.recorder.start(at:movie, mode: mode)
            switch purpose {
            case .observationDiagnostics: self.status = "観測ログの診断収録中 · 4秒で自動停止"
            case .measurement: self.status = "3台を収録中 · 最長30秒"
            case .countUp:
                self.status = "3台でカウントアップを収録中"
                self.countUp.start()
            case .countUpEvidence:
                self.status = "照合用の収録を開始しました"
                self.startEvidenceCapture(id: id)
            }
        }
        if let duration = purpose.automaticStopSeconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - LabClock.now) + duration) {
                guard self.state?.id == id, self.recording, !self.stopping else { return }
                self.stop()
            }
        }
        guard mode == nil else { return }
        DispatchQueue.main.asyncAfter(deadline:.now()+96) {
            guard self.sequence == id, self.state?.id == id else { return }
            self.stop(); self.state = nil
            self.status = "回収時間切れ。受信済みファイルと、各端末上の元データを確認してください。"
        }
    }

    func stop(reason: CountUpLiveSession.End = .operatorStopped) {
        guard let id = state?.id, !stopping else { return }
        if !recording { abort("開始前に中止しました"); return }
        stopping = true
        if isEvidence {
            stopEvidenceCapture(id: id, reason: reason)
        } else if isCountUp {
            countUp.stop(reason)
            DispatchQueue.main.asyncAfter(deadline: .now() + CountUpLiveSession.recoverySeconds) { [weak self] in
                guard let self, self.state?.id == id else { return }
                self.recoverCountUp(timedOut: true)
            }
        }
        recorder.stop()
        for slot in offered { peers[slot]?.send(.init(kind:"stop",id:id)) }
        status = "保存と転送を待っています"
    }

    private func abort(_ reason: String) {
        guard let id = state?.id else { return }
        for slot in offered { peers[slot]?.send(.init(kind:"stop",id:id)) }
#if POSE_TRACE_RECEIVER
        for peer in peers.values { peer.cancelTraceInbox(session: id) }
        expectedTraceConsents = [:]
#endif
        if let directory { recorder.cancelPreparation(at: directory.appendingPathComponent("mac.mov")) }
        if isGameRecording {
            if isEvidence {
                try? evidenceCapture?.stop(at: LabClock.now)
                try? evidenceCapture?.seal(end: .captureFailed, files: [])
                evidenceCapture = nil
                closeEvidenceTransfers()
                evidenceStatus = "照合用の収録は開始できませんでした。"
            } else { countUp.abort() }
            analysisRoutes.removeAll()
            for peer in peers.values { peer.countUpMediaRun = nil }
        }
        state = nil; stopping = false; recording = false; status = reason
    }

    private func file(_ name: String, at source: URL, from slot: LabSlot) {
        guard let job = state, let folder = directory, connected.contains(slot),
              let file = job.destination(for: name, from: slot) else { return }
        do {
            let destination = folder.appendingPathComponent(file)
            if isEvidence {
                let prefix = job.id.uuidString + "-"
                guard name.hasPrefix(prefix) else { return }
                let original = String(name.dropFirst(prefix.count))
                _ = try EvidenceRecordingPolicy.requireTransferable(source, name: original)
                try FileManager.default.moveItem(at: source, to: destination)
                if original == "run.json" {
                    let data = try Data(contentsOf: destination)
                    let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    guard let timing = manifest?["capture_timing"] as? [String: Any] else {
                        throw EvidenceRecordingPolicy.StorageFailure.transferLimit
                    }
                    if timing["evidence_storage_failure"] is String { evidenceStorageFailed(id: job.id) }
                    else if timing["evidence_interrupted"] as? Bool == true, evidenceEnd != .storageFailed {
                        evidenceEnd = .sourceLost
                        stop(reason: .sourceFailed)
                    }
                }
            } else {
                guard let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0,
                      Int64(bytes) <= (isGameRecording ? LabRecordingMode.countUpMediaLimit(file) :
                        (file.hasSuffix(".mov") ? 512_000_000 : 12_000_000)) else { return }
                try FileManager.default.copyItem(at: source, to: destination)
            }
            state?.saved(file,from:slot); received.insert(file)
            if slot.files.isSubset(of:received) { peers[slot]?.send(.init(kind:"received",id:job.id)) }
            completeIfReady()
        } catch {
            if isEvidence { evidenceStorageFailed(id: job.id) }
            status = slot.title + "のファイルをMacに保存できませんでした"
        }
    }

    private func completeIfReady() {
        guard state?.complete == true else { return }
        if isEvidence {
            recoverEvidence(timedOut: false)
            return
        }
        if isCountUp {
            if countUp.session?.didDrain == true { recoverCountUp(timedOut: false) }
            return
        }
        state = nil; stopping = false; recording = false
        status = "3台のファイルを保存済み。映像の同期精度は未判定です。"
    }

    private func recoverCountUp(timedOut: Bool) {
        let saved = countUp.recover(captureFilesComplete: state?.complete == true)
        analysisRoutes.removeAll()
        for peer in peers.values { peer.countUpMediaRun = nil }
        state = nil; stopping = false; recording = false
        if !saved { status = "ゲーム履歴を保存できませんでした。受信済みファイルは収録フォルダにあります。" }
        else if timedOut { status = "回収時間切れ。受信済みの記録を保存しました。" }
        else { status = "3台の記録とゲーム履歴を保存しました。" }
    }

    private func picture(_ jpeg: Data, from slot: LabSlot) {
        guard state == nil, connected.contains(slot), preview.contains(slot),
              let src = CGImageSourceCreateWithData(jpeg as CFData,nil),
              CGImageSourceGetType(src) as String? == UTType.jpeg.identifier,
              let p = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              (1...256).contains(w), (1...448).contains(h),
              let image = CGImageSourceCreateImageAtIndex(src,0,nil) else { return }
        let gen = UUID()
        images[slot] = image; imageGeneration[slot] = gen
        DispatchQueue.main.asyncAfter(deadline:.now()+2) {
            if self.imageGeneration[slot] == gen { self.images.removeValue(forKey:slot) }
        }
    }
}

struct ThreeLabView: View {
    @State private var showCountUpHistory = false
    @StateObject private var lab = ThreeControl()
    @State private var selected = ""
    @State private var showBoard = false
    @State private var showCalibration = false
    @State private var showDiagnosticsProbe = false
    @State private var showAISettings = false
    @State private var aiKeyInput = ""
    @State private var jevInput = ""
    @State private var jevEnabled = JevBox.configured
    @State private var jevBusy = false
    @State private var jevStatus: String?
    @AppStorage("PoseTrackAIUseSavedTypeSafeKey") private var useSavedJevKey = false
    @State private var aiEnabled = DartVisionReview.configured
    @State private var aiBusy = false
    @State private var aiStatus: String?
    @State private var showRemoveAIKey = false
    @AppStorage("PoseTrackAIUseSavedKey") private var useSavedAIKey = false
    @StateObject private var boardReview = BoardReviewModel()
    @StateObject private var calibrationModel = BoardReviewModel()

    private func loadSavedAIKey() async {
        guard useSavedAIKey,!aiEnabled,!aiBusy else { return }
        aiBusy=true
        defer { aiBusy=false }
        do {
            if let key=try await Task.detached(priority:.userInitiated,operation:{
                try DartVisionKeychain().read()
            }).value {
                aiEnabled=DartVisionReview.setSessionKey(key);aiStatus=nil
            } else { aiStatus="保存済みのキーが見つかりません。" }
        } catch { aiStatus="キーチェーンから読み込めません。macOSの許可を確認してください。" }
    }

    private func saveAIKey() {
        guard !aiBusy,DartVisionReview.acceptsKey(aiKeyInput) else { return }
        let key=aiKeyInput;aiKeyInput="";aiBusy=true;aiStatus=nil
        Task {
            defer { aiBusy=false }
            do {
                try await Task.detached(priority:.userInitiated,operation:{ try DartVisionKeychain().save(key) }).value
                useSavedAIKey=true;aiEnabled=DartVisionReview.setSessionKey(key);showAISettings=false
            } catch { aiStatus="キーチェーンに保存できませんでした。キーは有効化していません。" }
        }
    }

    private func removeSavedAIKey() {
        aiBusy=true
        Task {
            defer { aiBusy=false }
            do {
                try await Task.detached(priority:.userInitiated,operation:{ try DartVisionKeychain().remove() }).value
                useSavedAIKey=false;DartVisionReview.disableForSession();aiEnabled=false
                aiStatus="保存済みのキーを削除しました。"
            } catch { aiStatus="保存済みのキーを削除できませんでした。" }
        }
    }

    private func loadJevKey() async {
        guard useSavedJevKey,!jevEnabled,!jevBusy else { return }
        jevBusy=true
        defer { jevBusy=false }
        do {
            let key=try await Task.detached { try DartVisionKeychain(typeSafe:true).read() }.value
            JevBox.setKey(key);jevEnabled=JevBox.configured
            if !jevEnabled { jevStatus="保存済みのTypeSafeキーが見つかりません。" }
        } catch { jevStatus="キーチェーンからTypeSafeキーを読み込めません。" }
    }

    private func saveJevKey() {
        guard JevBox.acceptsKey(jevInput),!jevBusy else { return }
        let key=jevInput;jevInput="";jevBusy=true
        Task {
            defer { jevBusy=false }
            do {
                try await Task.detached { try DartVisionKeychain(typeSafe:true).save(key) }.value
                useSavedJevKey=true;JevBox.setKey(key);jevEnabled=JevBox.configured
                jevStatus="TypeSafeキーを保存しました。次回の入力は不要です。"
            } catch { jevStatus="TypeSafeキーをキーチェーンに保存できませんでした。" }
        }
    }

    private func removeJevKey() {
        guard !jevBusy else { return }
        jevBusy=true
        Task {
            defer { jevBusy=false }
            do {
                try await Task.detached { try DartVisionKeychain(typeSafe:true).remove() }.value
                useSavedJevKey=false;JevBox.setKey(nil);jevEnabled=false;jevStatus="保存済みのTypeSafeキーを削除しました。"
            } catch { jevStatus="TypeSafeキーを削除できませんでした。" }
        }
    }

    private func openCalibration() {
        lab.invalidateBoardSetup()
        calibrationModel.setLive()
        calibrationModel.requestAutoCalibration()
        showCalibration=true
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text(LabBuildScope.diagnostics ? "PoseTrack Diagnostics" : "Mac × iPhone × iPad").font(.largeTitle.bold())
                Spacer()
                Button(jevEnabled ? "AI設定…（Jev Box有効）" : aiEnabled ? "AI設定…（有効）" : "AI設定…") { showAISettings=true }
                    .disabled(lab.state != nil || !LabBuildScope.allowsExternalAI)
            }
            Text("盤面1台＋フォーム2台。動画・骨格は停止後に回収。").foregroundStyle(.secondary)
            HStack {
                Picker("盤面カメラ",selection:$selected) {
                    Text("選んでください").tag("")
                    ForEach(lab.devices,id:\.uniqueID) { device in Text(device.localizedName).tag(device.uniqueID) }
                }
                .disabled(lab.state != nil || lab.cameraBusy)
                Button("一覧更新") { lab.refreshDevices() }.disabled(lab.state != nil)
                Button(lab.canCalibrate(selected) ? "カメラ準備済み" : "選択したカメラを準備") {
                    lab.prepareCamera(selected)
                }
                    .disabled(selected.isEmpty || lab.state != nil || lab.cameraBusy || lab.canCalibrate(selected))
            }
            HStack(spacing:10) {
                VStack(alignment:.leading) {
                    Text("Mac / 盤面").bold()
                    ZStack {
                        Color.black
                        // Keep the preview layer attached throughout capture reconfiguration.
                        // Detaching it on the main thread can deadlock with stopRunning on the capture queue.
                        MacCameraView(session:lab.recorder.camera).opacity(lab.cameraReady ? 1 : 0)
                        if !lab.cameraReady {
                            Text(lab.cameraBusy ? "カメラ準備中…" : "カメラ未準備").foregroundStyle(.white)
                        }
                    }.frame(height:175).clipShape(RoundedRectangle(cornerRadius:8))
                }.frame(maxWidth:.infinity)
                ForEach(LabSlot.allCases,id:\.self) { slot in
                    VStack(alignment:.leading) {
                        Text(slot.title + " / フォーム").bold()
                        ZStack {
                            Color.black
                            if let image = lab.images[slot] {
                                Image(decorative:image,scale:1,orientation:.up).resizable().scaledToFit()
                            } else {
                                Text(lab.state != nil ? "収録中は共有停止" : "構図プレビューなし").foregroundStyle(.white)
                            }
                        }.frame(height:175).clipShape(RoundedRectangle(cornerRadius:8))
                        HStack {
                            if lab.remembered.contains(slot) {
                                Button("登録を解除", role:.destructive) { lab.forget(slot) }.disabled(lab.state != nil)
                            } else {
                                Button(slot.title + "を登録") { lab.pair(slot) }.disabled(lab.state != nil || lab.loadingRegistration)
                            }
                            if let code = lab.codes[slot] { Text(code).monospaced().textSelection(.enabled) }
                            else if let clock = lab.clocks[slot] {
                                Text(String(format:"RTT %.1f ms",clock.best_rtt_s*1000)).monospacedDigit()
                            } else if lab.connected.contains(slot) { Text("時計差を計測中") }
                            else { Text(lab.loadingRegistration ? "登録情報を確認中" : (lab.remembered.contains(slot) ? "登録済み · 接続待ち" : "未登録")).foregroundStyle(.secondary) }
                        }
                    }.frame(maxWidth:.infinity)
                }
            }
            HStack {
                Button("録画の準備を開く…") {
                    if boardReview.canChangeSource && !boardReview.live {
                        boardReview.setLive()
                        if let setup=lab.boardSetup { boardReview.useSetup(setup,referenceFrom:calibrationModel) }
                    }
                    showBoard=true
                }.buttonStyle(.borderedProminent).disabled(lab.boardSetup==nil || (!boardReview.live && !boardReview.canChangeSource))
                Button("停止して回収") { lab.stop() }.disabled(!lab.canStop)
                Button("時計差を再計測") { lab.sync() }.disabled(lab.state != nil || lab.connected.isEmpty)
                Button(lab.boardSetup == nil ? "盤面を補正…" : "盤面を補正し直す…") { openCalibration() }
                    .disabled(!lab.canCalibrate(selected))
                Button("盤面計測…") { showBoard = true }
                if !LabBuildScope.diagnostics {
                    Button("カウントアップ履歴…") { showCountUpHistory = true }
                        .sheet(isPresented: $showCountUpHistory) {
                            CountUpHistoryView(history: CountUpHistory(root: LabBuildScope.applicationSupportDirectory
                                .appendingPathComponent("CountUp", isDirectory: true)))
                            .frame(minWidth: 560, minHeight: 440)
                        }
                }
#if POSE_TRACE_RECEIVER
                if LabBuildScope.diagnostics {
                    Button("観測ログの4秒検証…") { showDiagnosticsProbe = true }
                        .disabled(!lab.cameraReady || lab.state != nil)
                }
#endif
                if let directory = lab.directory {
                    Button("収録フォルダ") { NSWorkspace.shared.open(directory) }
                    Text("\(lab.received.count) / 6")
                }
            }
            Text(lab.boardSetup == nil ? "録画前：盤面カメラを準備し、［盤面を補正…］で確認してください。" : "盤面補正済み。カメラやボードを動かしたら補正し直してください。")
                .font(.callout)
            Text(lab.status)
            if !LabBuildScope.diagnostics && !lab.evidenceRecordingActive {
                CountUpControls(controller: lab.countUp, busy: lab.state != nil,
                    verify: { lab.verifyCountUp() }, start: { lab.beginCountUp(cameraID: selected) })
            }
            if !lab.evidenceStatus.isEmpty { Text(lab.evidenceStatus).font(.footnote) }
            Text("着弾の自動候補は試験版。投球への記録・骨格照合は手動。iPadの完全なバックグラウンド撮影には非対応。").font(.footnote).foregroundStyle(.secondary)
            Spacer()
        }.padding(24)
        .onChange(of:selected) { _,_ in lab.invalidateBoardSetup() }
        .onChange(of:lab.cameraReady) { _,ready in
            if ready,!LabBuildScope.diagnostics,!showBoard,!showCalibration,lab.canCalibrate(selected) { openCalibration() }
        }
        .task { await loadSavedAIKey();await loadJevKey() }
        .sheet(isPresented:$showAISettings,onDismiss:{ aiKeyInput="";jevInput="" }) {
            VStack(alignment:.leading,spacing:12) {
                Text("TypeSafe Jev Box（試験版）").font(.title2.bold())
                Text("得点欄と新しい矢の範囲を探します。OpenAIとは別のキーです。画像の送信は検索・確認ボタンを押したときだけです。")
                    .fixedSize(horizontal:false,vertical:true)
                SecureField("TypeSafe APIキー",text:$jevInput).disabled(jevBusy)
                HStack {
                    Button("TypeSafeキーをキーチェーンに保存") { saveJevKey() }
                        .disabled(jevBusy || !JevBox.acceptsKey(jevInput))
                    if useSavedJevKey { Button("TypeSafeキーを削除") { removeJevKey() }.disabled(jevBusy) }
                }
                if jevEnabled {
                    Button("Jevを合成画像で確認") {
                        jevBusy=true;jevStatus="TypeSafeへ合成画像を送信中…"
                        Task { jevStatus=await JevBox.syntheticCheck();jevBusy=false }
                    }.disabled(jevBusy)
                }
                if let jevStatus { Text(jevStatus).font(.caption) }
                Divider()
                Text("OpenAI Decisions（既存の候補確認）").font(.headline)
                Text("キーはMacのキーチェーンに保存し、次回起動時も使います。画像を送るのはAI確認ボタンを押したときだけです。")
                    .fixedSize(horizontal:false,vertical:true)
                SecureField("OpenAI APIキー",text:$aiKeyInput).disabled(aiBusy)
                if let aiStatus { Text(aiStatus).font(.caption) }
                if aiEnabled {
                    Button("合成画像で接続を確認") {
                        aiBusy=true;aiStatus="OpenAIへ合成画像を送信中…"
                        Task {
                            aiStatus=await DartVisionReview.syntheticCheck()
                            aiBusy=false
                        }
                    }.disabled(aiBusy)
                }
                if aiBusy { ProgressView().controlSize(.small) }
                HStack {
                    if useSavedAIKey {
                        Button("保存を解除…") { showRemoveAIKey=true }.disabled(aiBusy)
                    }
                    Spacer()
                    Button("閉じる") { showAISettings=false }.keyboardShortcut(.cancelAction).disabled(aiBusy || jevBusy)
                    Button("キーチェーンに保存して有効にする") { saveAIKey() }
                        .keyboardShortcut(.defaultAction).disabled(aiBusy || !DartVisionReview.acceptsKey(aiKeyInput))
                }
            }.padding(22).frame(width:510)
             .confirmationDialog("このMacに保存したAPIキーを削除しますか？",isPresented:$showRemoveAIKey,titleVisibility:.visible) {
                 Button("削除",role:.destructive) { removeSavedAIKey() }
                 Button("キャンセル",role:.cancel) { }
             }
        }
#if POSE_TRACE_RECEIVER
        .sheet(isPresented: $showDiagnosticsProbe) {
            VStack(alignment: .leading, spacing: 14) {
                Text("観測ログの4秒検証").font(.title2.bold())
                Text("Mac・iPad（正面）・iPhone（側面）で今回だけ4秒収録します。投球とマイクは使いません。端末の録画と観測ログは各端末とこのMacにローカル保存します。")
                ForEach(LabSlot.allCases, id: \.rawValue) { slot in
                    Text(lab.sourceReadinessDescription(slot)).font(.footnote)
                }
                if !lab.diagnosticsStatus.isEmpty { Text(lab.diagnosticsStatus) }
                Text(lab.status)
                HStack {
                    Button("4秒テストを開始") {
                        lab.startDiagnosticProbe(cameraID: selected)
                    }.disabled(!lab.canStartDiagnostics)
                    Button("停止して回収") { lab.stop() }.disabled(!lab.canStop)
                    Button("閉じる") { showDiagnosticsProbe = false }.disabled(lab.state != nil)
                }
                Menu("Macの観測ログ") {
                    if lab.diagnosticsCopies.isEmpty { Text("保存されたコピーはありません") }
                    ForEach(lab.diagnosticsCopies, id: \.lease) { copy in
                        Button("Macのコピーを削除：\(copy.lease.takeID.uuidString.prefix(8))", role: .destructive) {
                            lab.discardDiagnosticsCopy(copy)
                        }.disabled(lab.state != nil)
                    }
                }.onAppear { lab.loadDiagnosticsCopies() }
            }.padding(24).frame(width: 660)
        }
#endif
        .sheet(isPresented:$showCalibration,onDismiss:{ lab.recorder.boardFeed.setActive(false) }) {
            VStack {
                HStack {
                    Spacer()
                    Button("キャンセル") { showCalibration=false }
                        .keyboardShortcut(.cancelAction)
                    Button(calibrationModel.jevScoreCandidate != nil ? "得点枠と補正をまとめて確定" : "補正を確定") {
                        guard let setup=calibrationModel.reviewedSetup,
                              calibrationModel.jevScoreCandidate != nil || calibrationModel.scoreRegion != nil else { return }
                        if calibrationModel.jevScoreCandidate != nil { calibrationModel.applyJevScore() }
                        calibrationModel.saveReference(prepareLiveImpact:true)
                        guard calibrationModel.hasImpactReference else { return }
                        lab.acceptBoardSetup(setup,cameraID:selected)
                        if boardReview.canChangeSource {
                            boardReview.setLive()
                            boardReview.useSetup(setup,referenceFrom:calibrationModel)
                        }
                        showCalibration=false
                    }.buttonStyle(.borderedProminent)
                     .disabled(calibrationModel.reviewedSetup==nil || !lab.canCalibrate(selected) ||
                               (calibrationModel.jevScoreCandidate==nil && calibrationModel.scoreRegion==nil))
                }.padding([.top,.trailing],12)
                BoardReviewView(model:calibrationModel,calibrationOnly:true)
            }.frame(minWidth:940,minHeight:565)
             .onAppear { lab.recorder.boardFeed.setActive(true) }
             .onReceive(lab.recorder.boardFeed.$latest) { calibrationModel.incoming($0) }
        }
        .sheet(isPresented:$showBoard,onDismiss:{ boardReview.stopImpactPreview(); lab.recorder.boardFeed.setImpactConfig(nil); lab.recorder.boardFeed.setActive(false) }) {
            VStack {
                HStack {
                    Spacer()
#if POSE_TRACE_RECEIVER
                    if !LabBuildScope.diagnostics {
                        Toggle("次の録画の観測ログをMacにも保存", isOn: $lab.saveNextDiagnostics)
                            .disabled(lab.state != nil)
                        if lab.saveNextDiagnostics {
                            Toggle("iPadが正面、iPhoneが側面", isOn: $lab.iPadFrontView)
                            Text("端末側でも次の録画での転送を有効にしてください。")
                                .font(.caption)
                        }
                    }
                    if !lab.diagnosticsStatus.isEmpty {
                        Text(lab.diagnosticsStatus).font(.caption)
                    }
                    Menu("Macの観測ログ") {
                        if lab.diagnosticsCopies.isEmpty { Text("保存されたコピーはありません") }
                        ForEach(lab.diagnosticsCopies, id: \.lease) { copy in
                            Button("Macのコピーを削除：\(copy.lease.takeID.uuidString.prefix(8))", role: .destructive) {
                                lab.discardDiagnosticsCopy(copy)
                            }.disabled(lab.state != nil)
                        }
                    }.onAppear { lab.loadDiagnosticsCopies() }
#endif
                    Button("3台の録画を開始") {
                        guard boardReview.impactStartIssue==nil else { return }
                        lab.begin(cameraID:selected)
                    }.disabled(!lab.canStart || boardReview.impactStartIssue != nil)
                    Button("停止して回収") { lab.stop() }.disabled(!lab.canStop)
                    Text(lab.status).lineLimit(1)
                    if lab.state != nil { Text("ライブ骨格 (lab.livePoseReceipts) 件").monospacedDigit() }
                    Button("閉じる") { showBoard=false }.padding(.trailing,12)
                }.padding(.top,10)
                if lab.state==nil,let issue=boardReview.impactStartIssue {
                    Text("録画前："+issue).font(.callout).foregroundStyle(.orange)
                }
                BoardReviewView(model:boardReview,afterSourceChange:{ lab.recorder.boardFeed.setActive($0) },
                    synchronizedFolder:lab.directory, livePoseAt:{ lab.livePose(near:$0) },
                    recording:lab.state != nil)
            }.frame(minWidth:1000,minHeight:690)
             .onReceive(lab.recorder.boardFeed.$latest) { boardReview.incoming($0) }
             .onReceive(lab.recorder.boardFeed.impactSamples) { boardReview.addImpactSample($0) }
             .onChange(of:lab.state != nil) { _,active in
                if active { lab.recorder.boardFeed.setImpactConfig(boardReview.armImpactPreview()) }
                else { boardReview.stopImpactPreview();lab.recorder.boardFeed.setImpactConfig(nil) }
             }
             .onAppear {
                if boardReview.live { lab.recorder.boardFeed.setActive(true) }
                if lab.state != nil { lab.recorder.boardFeed.setImpactConfig(boardReview.armImpactPreview()) }
             }
        }
    }
}

extension ThreeControl {
    var evidenceRecordingActive: Bool { isEvidence }

    func verifyAndBeginEvidence(cameraID: String, composition: CountUpEvidence.Composition) {
        guard LabBuildScope.countUpVerification, state == nil, awaitingMac == nil,
              cameraReady, cameraID == selectedCameraID, !cameraID.isEmpty, connected.count == 2,
              composition.ready else {
            evidenceStatus = "3台の接続、画角、採点表示、安全な設置を確認してください。"
            return
        }
        let root = ThreeCapturePurpose.countUpEvidence.recordingRoot(documents: LabBuildScope.documentsDirectory,
            applicationSupport: LabBuildScope.applicationSupportDirectory)
        do {
            try DiagnosticsProbeStorage.prepare(root: root)
            try EvidenceRecordingPolicy.requireSpace(at: root, bytes: EvidenceRecordingPolicy.macPreflightBytes)
            let marker = root.appendingPathComponent(".write-" + UUID().uuidString)
            try Data().write(to: marker, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: marker)
        } catch EvidenceRecordingPolicy.StorageFailure.lowSpace {
            evidenceStatus = "Macの照合用保存先に必要な空き容量がありません。"
            return
        } catch {
            evidenceStatus = "Macの照合用保存先を準備できませんでした。"
            return
        }
        guard evidenceEpochs().count == 2 else {
            evidenceStatus = "両端末の認証済み接続を確認してください。"
            return
        }
        evidenceComposition = composition
        evidenceProbes = .init()
        evidenceRequests.removeAll()
        let check = UUID()
        evidenceCheck = check
        evidenceStatus = "両端末の保存先と時計の応答を確認しています。"
        sendEvidenceProbes()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.evidenceCheck == check else { return }
            self.evidenceCheck = nil
            guard self.evidenceProbes.canPrepare(epochs: self.evidenceEpochs(), now: LabClock.now),
                  self.selectedCameraID == cameraID, self.state == nil else {
                self.evidenceStatus = "両端末で上限付きの保存先と時計の応答を確認できませんでした。3台とも同じ検証版を開いてください。"
                return
            }
            self.begin(cameraID: cameraID, purpose: .countUpEvidence)
            if !self.isEvidence { self.evidenceStatus = self.status }
        }
    }

    private func evidenceEpochs() -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: connected.compactMap { slot in
            peers[slot]?.registeredAuthenticatedEpoch.map { (slot.rawValue, $0) }
        })
    }

    private func evidenceWriterClocks() -> [LabSlot: Estimate] {
        let now = LabClock.now
        guard evidenceProbes.canPrepare(epochs: evidenceEpochs(), now: now) else { return [:] }
        return Dictionary(uniqueKeysWithValues: LabSlot.allCases.compactMap { slot in
            guard let probe = evidenceProbes.latest[slot.rawValue], let offset = probe.offset, let rtt = probe.roundTrip else { return nil }
            return (slot, Estimate(remote_minus_mac_s: offset.lowerBound + rtt / 2, best_rtt_s: rtt,
                                   probe_host_s: (probe.macSent + probe.macReceived) / 2))
        })
    }

    private func sendEvidenceProbes() {
        let now = LabClock.now
        evidenceRequests = evidenceRequests.filter { now - $0.value.sent <= 2 }
        for slot in connected {
            guard let peer = peers[slot], let epoch = peer.registeredAuthenticatedEpoch else { continue }
            let id = UUID(), sent = LabClock.now
            evidenceRequests[id] = (slot, epoch, sent)
            if !peer.send(.init(kind: "evidence-clock", id: id, a: sent,
                                evidenceVideoSinkVersion: EvidenceRecordingPolicy.boundedWriterVersion)) {
                evidenceRequests.removeValue(forKey: id)
            }
        }
    }

    private func receiveEvidenceClock(_ message: LabMessage, id: UUID, slot: LabSlot) {
        guard let request = evidenceRequests.removeValue(forKey: id), request.slot == slot,
              peers[slot]?.registeredAuthenticatedEpoch == request.epoch,
              message.evidenceVideoSinkVersion == EvidenceRecordingPolicy.boundedWriterVersion,
              let received = message.b, let sent = message.c else { return }
        let now = LabClock.now
        guard now - request.sent <= 2 else { return }
        let probe = CountUpEvidence.Probe(slot: slot.rawValue, epoch: request.epoch, macSent: request.sent,
            remoteReceived: received, remoteSent: sent, macReceived: now, localWriterReady: message.evidenceWriterReady == true)
        if isEvidence {
            do { try evidenceCapture?.probe(probe, authenticatedEpoch: request.epoch) }
            catch { evidenceEnd = .storageFailed; stop() }
            updateEvidenceStatus()
        } else if evidenceCheck != nil {
            _ = evidenceProbes.record(probe, expectedEpoch: request.epoch)
        }
    }

    private func startEvidenceCapture(id: UUID) {
        countUpAcquisition?.startEvidenceScores(gameID: id) { [weak self] event in
            guard let self, self.state?.id == id, self.recording, !self.stopping else { return }
            do {
                if try self.evidenceCapture?.observeScore(event, receivedAt: LabClock.now) == true {
                    self.evidenceEnd = .finishCandidate
                    self.stop()
                }
            } catch {
                self.evidenceEnd = .storageFailed
                self.stop()
            }
            self.updateEvidenceStatus()
        }
        updateEvidenceStatus()
        tickEvidence(id: id)
        guard let end = evidenceCapture?.plan.scheduledStartMacSeconds else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end + EvidenceRecordingPolicy.duration - LabClock.now)) { [weak self] in
            guard let self, self.state?.id == id, self.isEvidence, !self.stopping else { return }
            self.evidenceEnd = .durationLimit
            self.stop()
        }
    }

    private func tickEvidence(id: UUID) {
        guard state?.id == id, isEvidence, !stopping else { return }
        do {
            guard let folder = directory else { throw EvidenceRecordingPolicy.StorageFailure.writerFailed }
            try EvidenceRecordingPolicy.requireSpace(at: folder, bytes: EvidenceRecordingPolicy.freeFloor)
            try evidenceCapture?.flush()
        } catch { evidenceEnd = .storageFailed; stop(); return }
        sendEvidenceProbes()
        updateEvidenceStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + CountUpEvidence.probePeriod) { [weak self] in
            self?.tickEvidence(id: id)
        }
    }

    private func appendEvidence(_ event: CountUpEvidence.Event) {
        guard state?.id == evidenceCapture?.plan.id, !stopping else { return }
        do { try evidenceCapture?.append(event) }
        catch { evidenceEnd = .storageFailed; stop() }
    }

    private func updateEvidenceStatus() {
        guard let run = evidenceCapture, !stopping else { return }
        let now = LabClock.now
        let states = run.plan.epochs.map { run.ledger.status(slot: $0.key, epoch: $0.value, now: now) }
        let clock = states.allSatisfy { $0 == .observed }
            ? "時計への応答を記録中。区間内の同期精度は未検証"
            : "時計応答の欠落または変動があります。同期は未検証"
        evidenceStatus = "採点候補 \(run.candidateCount) / 24投、リリース候補 \(evidenceSideCandidates)件。\(clock)"
    }

    private func stopEvidenceCapture(id: UUID, reason: CountUpLiveSession.End) {
        if evidenceEnd == .operatorStop {
            switch reason {
            case .sourceFailed: evidenceEnd = .sourceLost
            case .captureFailed: evidenceEnd = .captureFailed
            default: break
            }
        }
        do { try evidenceCapture?.stop(at: LabClock.now) }
        catch { evidenceEnd = .storageFailed }
        countUpAcquisition?.stopEvidenceScores()
        evidenceStatus = "照合用の元記録を回収中です。"
        DispatchQueue.main.asyncAfter(deadline: .now() + CountUpEvidence.recoverySeconds) { [weak self] in
            guard let self, self.state?.id == id, self.isEvidence else { return }
            self.recoverEvidence(timedOut: true)
        }
    }

    private func evidenceStorageFailed(id: UUID) {
        guard isEvidence, state?.id == id else { return }
        evidenceEnd = .storageFailed
        if !stopping { stop(reason: .captureFailed) }
    }

    private func closeEvidenceTransfers() {
#if POSE_COUNTUP_VERIFICATION
        for peer in peers.values { peer.closeEvidenceTransfer() }
#endif
    }

    private func recoverEvidence(timedOut: Bool) {
        let files = received.sorted() + (state?.macSaved == true ? ["mac.mov", "mac-timing.json"] : [])
        do {
            try evidenceCapture?.seal(end: evidenceEnd, files: files)
            if evidenceEnd == .storageFailed {
                evidenceStatus = "容量の制限または保存・コピーのエラーで中断しました。今回の記録は不完全です。保存済みのファイルは残ります。"
            } else if timedOut {
                evidenceStatus = "回収期限までの記録を保存しました。今回の記録は不完全です。未回収の記録は撮影端末を確認してください。"
            } else if evidenceEnd == .sourceLost || evidenceEnd == .captureFailed {
                evidenceStatus = "収録を中断しました。今回の記録は不完全です。保存済みのファイルは残ります。"
            } else {
                evidenceStatus = "3台の照合用ファイルを保存しました。投数・測定精度・助言は未検証です。"
            }
        } catch { evidenceStatus = "候補の索引を保存できませんでした。受信済みファイルは収録フォルダに残ります。" }
        closeEvidenceTransfers()
        evidenceCapture = nil
        evidenceComposition = nil
        evidenceRequests.removeAll()
        analysisRoutes.removeAll()
        for peer in peers.values { peer.countUpMediaRun = nil }
        state = nil
        stopping = false
        recording = false
        status = evidenceStatus
    }
}
