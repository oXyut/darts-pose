import Combine
import Foundation

/// Runs the native board/score adapters and authenticates the analysis pose route.
/// A verified venue registration and a direct release detector are installed separately.
final class CountUpAcquisition {
    typealias Pose = LivePoseReleaseAdapter

    struct BoardReference {
        let setup: BoardSetupSnapshot
        let emptyBoard: ImpactSlice
        let calibration: BoardDistanceValidation.ValidatedCalibration
    }

    struct PoseRoute {
        let stream: UUID
        let view: LivePoseStream.View
        let connection: UUID
    }

    struct ThrowSearch {
        let slot: CountUpIntegration.IndexedSlot
        let cutoffUS: Int64
        let boardTimingErrorSeconds: Double
        let contact: (LiveBoardImpactAdapter.Candidate) -> LiveBoardImpactAdapter.ContactReview
    }

    struct Setup {
        let scoreOCR: CountUpScoreOCR
        let scoreRegistration: (BoardVideoFrame) -> CountUpScoreOCR.Registration
        let verifiedPreparation: () throws -> CountUpLiveSession.Preparation
        let boardReference: () -> BoardReference?
        let poseClock: (LivePoseStream.View) -> Pose.Clock?
        let rotation: (LivePoseStream.View) -> TwoViewPoseFeatures.RasterRotation
        var sideTiming: () -> SideReleaseTiming? = { nil }
        let frontUpperArmPixels: Double
        /// Flush full original batches and independent score rows, then emit drained.
        let drain: (CountUpLiveSession.Scope, @escaping (CountUpLiveSession.Input) -> Void) -> Void
    }

    private struct OriginalPoseBatch: Codable {
        let schemaVersion = 1
        let setup: LivePoseStream.Setup
        let packets: [LivePoseStream.Frame]
    }

    private let setup: Setup
    private let feed: BoardFeed
    private let history: CountUpHistory
    private var score: CountUpLiveScoreAdapter
    private var board = LiveBoardImpactAdapter()
    private var frames: [ImpactSlice] = []
    private var buffers: [LivePoseStream.View: Pose.ViewBuffer] = [:]
    private var releases = SideReleaseSeries()
    private struct WindowKey: Hashable {
        let release: UUID
        let slot: UUID
        let view: LivePoseStream.View
    }
    private var closedWindows: [WindowKey: Pose.Window] = [:]
    private var raw: [LivePoseStream.View: [LivePoseStream.Frame]] = [:]
    private var scoreFrames: AnyCancellable?
    private var boardFrames: AnyCancellable?
    private var scope: CountUpLiveSession.Scope?
    private var emit: ((CountUpLiveSession.Input) -> Void)?
    private var emitEvidenceScore: ((CountUpCore.Event) -> Void)?
    private var preparation: CountUpLiveSession.Preparation?
    private var approvedPoseClocks: [LivePoseStream.View: Pose.Clock] = [:]

    init(setup: Setup, feed: BoardFeed, history: CountUpHistory) {
        self.setup = setup
        self.feed = feed
        self.history = history
        score = .init(gameID: UUID(), ocr: setup.scoreOCR)
        scoreFrames = feed.$latest.compactMap { $0 }.sink { [weak self] in self?.scoreFrame($0) }
        boardFrames = feed.impactSamples.sink { [weak self] point in
            guard let self else { return }
            self.frames.append(point)
            self.frames.removeAll { $0.t < point.t - 3 }
            self.board.observeAlignment(point)
        }
        feed.setActive(true)
    }

    func adapters() -> CountUpLiveAdapters {
        .init(prepare: { [weak self] in
            guard let self else { throw CountUpLiveSession.Failure.invalidInput }
            let evidence = try self.setup.verifiedPreparation()
            let boardReady = self.armBoard()
            let frontArm = self.setup.frontUpperArmPixels
            var connections = evidence.connections
            var clockErrors = evidence.clockErrorUS
            var clockCoverage: [ThrowEventMatcher.Source: ThrowEventMatcher.Interval] = [:]
            self.approvedPoseClocks.removeAll()
            let now = LabClock.now
            for (view, source) in [(LivePoseStream.View.front, ThrowEventMatcher.Source.front), (.side, .side)] {
                guard let clock = self.setup.poseClock(view), clock.isValid,
                      clock.connectionID == connections[source]?.id, clock.errorSeconds <= 0.015,
                      let error = Int64(exactly: (clock.errorSeconds * 1_000_000).rounded(.up)),
                      let coverage = clock.certifiedCoverageUS,
                      clock.covers(mac: now, through: now + CountUpLiveSession.requiredClockCoverageSeconds) else {
                    connections.removeValue(forKey: source)
                    continue
                }
                clockErrors[source] = max(clockErrors[source] ?? error, error)
                clockCoverage[source] = coverage
                self.approvedPoseClocks[view] = clock
            }
            let result = CountUpLiveSession.Preparation(
                display: self.score.canStart ? evidence.display : nil,
                front: frontArm.isFinite && frontArm > 0 ? evidence.front : nil, side: evidence.side,
                boardCalibration: boardReady ? evidence.boardCalibration : nil, connections: connections,
                clockErrorUS: clockErrors, preservesOriginals: evidence.preservesOriginals,
                configuration: evidence.configuration, flightTimeUS: evidence.flightTimeUS,
                releaseDetectorValidated: self.setup.sideTiming()?.isVerified(
                    for: evidence.configuration.conditions.captureCompatibilityID) == true,
                poseClockCoverageUS: clockCoverage)
            self.preparation = result
            return result
        }, start: { [weak self] scope, emit in
            guard let self, self.score.bindPreparedGame(scope.gameID) else { emit(.sourceFailed); return }
            self.scope = scope
            self.emit = emit
        }, stop: { [weak self] in
            guard let self else { return }
            for view in self.buffers.keys { self.persistPose(view) }
            if let scope = self.scope, let emit = self.emit { self.setup.drain(scope, emit) }
        }, finish: { [weak self] in
            guard let self else { return }
            self.emit = nil
            self.scope = nil
            self.buffers.removeAll()
            self.raw.removeAll()
            self.releases = .init()
            self.closedWindows.removeAll()
            self.approvedPoseClocks.removeAll()
            self.score = .init(gameID: UUID(), ocr: self.setup.scoreOCR)
            self.board = .init()
        })
    }


    /// The caller supplies a fresh independently validated empty-board generation after retrieval.
    @discardableResult
    func armBoard() -> Bool {
        guard let reference = setup.boardReference() else { return false }
        if board.activeRevision == reference.calibration.revision { return true }
        guard let crop = board.install(reference.setup, emptyBoard: reference.emptyBoard, validated: reference.calibration,
                                       at: reference.emptyBoard.t) else { return false }
        feed.setImpactConfig(crop)
        return true
    }

    private func scoreFrame(_ frame: BoardVideoFrame) {
        guard let ns = UInt64(exactly: (frame.seconds * 1_000_000_000).rounded(.down)),
              let update = score.observe(frame.image, registration: setup.scoreRegistration(frame), at: ns) else { return }
        for event in update.events {
            if case .collectionStarted = event.input {
                board.beganRetrieval(at: atCaptureTime(event))
            }
            if case .collectionCompleted = event.input { _ = armBoard() }
            emit?(.scoreEvent(event))
            emitEvidenceScore?(event)
        }
    }

    private func atCaptureTime(_ event: CountUpCore.Event) -> Double { Double(event.evidence.observedAt) / 1_000_000_000 }

    func startEvidenceScores(gameID: UUID, receiver: @escaping (CountUpCore.Event) -> Void) {
        guard scope == nil, score.bindPreparedGame(gameID) else { return }
        emitEvidenceScore = receiver
    }

    func stopEvidenceScores() {
        if emitEvidenceScore != nil { score = .init(gameID: UUID(), ocr: setup.scoreOCR) }
        emitEvidenceScore = nil
    }

    func receive(_ input: CountUpLiveSession.Input) { emit?(input) }

    func ingest(_ packet: LivePoseStream.Packet, route: PoseRoute, arrivedAt: Double) {
        guard let scope else { return }
        switch packet {
        case .setup(let header):
            guard header.recordingID == scope.recordingID, header.streamID == route.stream,
                  header.view == route.view, header.connectionID == route.connection,
                  buffers[route.view] == nil, let clock = approvedPoseClocks[route.view],
                  clock.connectionID == route.connection else { return }
            guard let buffer = Pose.ViewBuffer(scope: scope, setup: header, clock: clock) else { return }
            buffers[route.view] = buffer
            let view: ObservationArchive.View = route.view == .front ? .front : .side
            emit?(.originalGrid(.init(view: view, streamID: header.streamID, connectionID: header.connectionID,
                firstSequence: 0, firstMacSeconds: clock.macSeconds(header.sourceOriginSeconds), periodSeconds: header.period)))
        case .frame(let frame):
            guard frame.streamID == route.stream, var buffer = buffers[route.view] else { return }
            // Any older candidate would have already missed its live presentation deadline.
            buffer.discard(beforeMacSeconds: arrivedAt - 6)
            let result = buffer.ingest(frame, arrivalSeconds: arrivedAt)
            buffers[route.view] = buffer
            switch result {
            case .accepted, .conflictingSlot:
                raw[route.view, default: []].append(frame)
                if raw[route.view, default: []].count >= 60 { persistPose(route.view) }
            default: break
            }
        }
    }

    func ingestRelease(_ transition: SideReleaseDetector.Transition, route: PoseRoute, arrivedAt: Double) {
        guard let scope, route.view == .side, route.stream == transition.streamID,
              route.connection == transition.connectionID, let side = buffers[.side],
              let entry = releases.record(transition, arrivedAt: arrivedAt, setup: side.setup) else { return }
        let root = history.archive.root.appendingPathComponent(scope.gameID.uuidString, isDirectory: true)
            .appendingPathComponent("side-release-observations", isDirectory: true)
        do { try history.archive.store(entry, at: root.appendingPathComponent(entry.id.uuidString + ".json")) }
        catch { emit?(.sourceFailed) }
    }

    private func persistPose(_ view: LivePoseStream.View) {
        guard let scope, let stream = buffers[view]?.setup, let packets = raw[view], !packets.isEmpty else { return }
        let root = history.archive.root.appendingPathComponent(scope.gameID.uuidString, isDirectory: true)
            .appendingPathComponent("live-pose-wire", isDirectory: true)
        do {
            try history.archive.store(OriginalPoseBatch(setup: stream, packets: packets),
                                      at: root.appendingPathComponent(UUID().uuidString + ".json"))
            raw[view] = []
        } catch { emit?(.sourceFailed) }
    }

    /// Called after the board and pose candidate series is closed for this physical throw.
    /// Missing contact or direct release stays missing even when OCR has a confirmed score.
    func match(_ search: ThrowSearch, competitors: [CountUpIntegration.IndexedSlot]) throws {
        guard let scope, let emit else { return }
        let compatibleID = preparation?.configuration.conditions.captureCompatibilityID
        var releaseCandidates: [ThrowEventMatcher.Observation] = []
        if let side = buffers[.side], let compatibleID, let preparation {
            releaseCandidates = releases.candidates(buffer: side, timing: setup.sideTiming(),
                captureCompatibilityID: compatibleID, cutoffUS: search.cutoffUS).filter { release in
                    guard let capture = release.capture, capture.lowerBound >= 0 else { return false }
                    return ([search.slot] + competitors).contains { entry in
                        guard let impact = entry.candidate.impactSearch, impact.lowerBound >= 0 else { return false }
                        return preparation.flightTimeUS.overlaps(
                            (impact.lowerBound - capture.upperBound)...(impact.upperBound - capture.lowerBound))
                    }
                }
        }

        let candidate = search.slot.candidate.impactSearch.flatMap { time in
            board.inspect(frames, search: Double(time.lowerBound) / 1_000_000 ... Double(time.upperBound) / 1_000_000)
        }
        var impacts: [ThrowEventMatcher.Observation] = []
        var distances: [UUID: CountUpIntegration.BoardInput] = [:]
        if let candidate, let connection = preparation?.connections[.board]?.id,
           let observation = candidate.observation(scope: scope, connectionID: connection,
               receivedAtS: Double(search.cutoffUS) / 1_000_000, timingUncertaintyS: search.boardTimingErrorSeconds) {
            impacts.append(observation)
            distances[observation.id] = board.reading(candidate, review: search.contact(candidate),
                                                       dartsliveHomeScore: nil).boardInput
        }
        emit(.board(.init(observations: impacts, evidence: distances, slots: [search.slot] + competitors)))

        var poses = releaseCandidates
        var views: [UUID: CountUpIntegration.PoseInput] = [:]
        if let preparation {
            let arm: TwoViewPoseFeatures.ThrowingArm = preparation.configuration.conditions.throwingArm == .left ? .left : .right
            for release in releaseCandidates {
                for (view, buffer) in buffers {
                    let proof = view == .front ? preparation.front : preparation.side
                    let key = WindowKey(release: release.id, slot: search.slot.candidate.id, view: view)
                    if closedWindows[key] == nil,
                       case .ready(let window) = try buffer.window(id: UUID(), throwID: search.slot.candidate.id,
                        release: release, arm: arm, rotation: setup.rotation(view),
                        preparationUpperArmPixels: view == .front ? setup.frontUpperArmPixels : nil,
                        featureError: proof?.independentGeometryError, receiptCutoffUS: search.cutoffUS,
                        displayDeadlineUS: search.slot.candidate.displayDeadline) {
                        closedWindows[key] = window
                    }
                    if let window = closedWindows[key] {
                        poses.append(window.observation)
                        views[window.observation.id] = window.input
                    }
                }
            }
        }
        emit(.pose(.init(observations: poses, evidence: views)))
        emit(.closeMatch(receiptCutoffUS: search.cutoffUS))
    }
}
