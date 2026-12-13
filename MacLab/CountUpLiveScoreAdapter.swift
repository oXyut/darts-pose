import CoreGraphics
import Foundation

/// Converts registered score frames to the same events used by CountUpIntegration.accept(_:).
/// Give each game a fresh adapter and deliver the returned events in order.
struct CountUpLiveScoreAdapter {
    struct Update {
        let status: CountUpScoreOCR.Status
        let events: [CountUpCore.Event]
    }

    private struct Stable<Value: Equatable> {
        struct Sample {
            let value: Value
            let firstAt: UInt64
        }

        private var sample: Sample?
        private var count = 0

        mutating func observe(_ value: Value?, at time: UInt64) -> Sample? {
            guard let value else {
                self = Self()
                return nil
            }
            if sample?.value == value {
                count = min(3, count + 1)
            } else {
                sample = Sample(value: value, firstAt: time)
                count = 1
            }
            guard let sample, count >= 3, time - sample.firstAt >= 240_000_000 else { return nil }
            return sample
        }
    }

    private struct RoundState: Equatable {
        let phase: CountUpScoreOCR.Phase
        let round: Int
    }

    private struct Progress: Equatable {
        let round: Int?
        let occupied: Int
    }

    private struct Points: Equatable {
        let position: CountUpCore.Position
        let value: Int
    }

    private struct Total: Equatable {
        let phase: CountUpScoreOCR.Phase?
        let value: Int
    }

    private static let observationGap: UInt64 = 700_000_000
    private(set) var gameID: UUID
    private let ocr: CountUpScoreOCR
    private var lastFrameAt: UInt64?
    private var preparedProfile: String?
    private var activeProfile: String?
    private var ready = Stable<String>()
    private var screenVisibility = Stable<Bool>()
    private var phase = Stable<CountUpScoreOCR.Phase>()
    private var roundState = Stable<RoundState>()
    private var progress = Stable<Progress>()
    private var total = Stable<Total>()
    private var points = Array(repeating: Stable<Points>(), count: CountUpCore.throwsPerRound)
    private var currentRound = 1
    private var collectingSince: UInt64?
    private var collectionTotal: Stable<Total>.Sample?
    private var lastVisible: Bool?
    private var lastTotal: Int?
    private var largestOccupied = 0
    private var missing: Set<CountUpCore.Position> = []
    private var reported: [CountUpCore.Position: Set<Int>] = [:]
    private var unmatchedProgress: [Int: Int] = [:]
    private var finished = false

    init(gameID: UUID, ocr: CountUpScoreOCR) {
        self.gameID = gameID
        self.ocr = ocr
    }

    /// Stable, readable first-round setup with the verified individual layout.
    var canStart: Bool { preparedProfile != nil && activeProfile == nil }

    mutating func bindPreparedGame(_ gameID: UUID) -> Bool {
        guard canStart else { return false }
        self.gameID = gameID
        return true
    }

    /// `time` is the original frame time on the shared Mac monotonic clock, in nanoseconds.
    /// Frames arriving out of order are ignored.
    mutating func observe(_ image: CGImage, registration: CountUpScoreOCR.Registration, at time: UInt64) -> Update? {
        if let lastFrameAt {
            guard time > lastFrameAt else { return nil }
            if time - lastFrameAt > Self.observationGap {
                resetReads()
            }
        }
        lastFrameAt = time
        let frame = ocr.read(image, registration: registration)
        guard !finished else { return Update(status: frame.status, events: []) }
        var events: [CountUpCore.Event] = []
        let visible = screenVisibility.observe(visibility(frame.status), at: time)
        switch (frame.status, frame.read) {
        case let (.visible(id, true, _), .individual(read)) where activeProfile == nil || activeProfile == id:
            accept(read, profileID: id, at: time, events: &events)
        case let (.visible(_, false, _), .totalOnly(value)) where activeProfile != nil:
            resetIndividualReads()
            if let sample = total.observe(value.map { Total(phase: nil, value: $0) }, at: time),
               sample.value.value != lastTotal {
                lastTotal = sample.value.value
                // Neither round nor throw position comes from a standalone total.
                events.append(event(.aggregateOnly(round: nil, displayedTotal: sample.value.value), at: sample.firstAt))
            }
        default:
            resetReads(keepingVisibility: true)
        }
        if activeProfile != nil, !finished, let visible, visible.value != lastVisible {
            lastVisible = visible.value
            events.append(event(.scoreDisplayAvailability(isVisible: visible.value), at: time))
        }
        return Update(status: frame.status, events: events)
    }

    private mutating func accept(_ read: CountUpScoreOCR.IndividualRead, profileID: String, at time: UInt64,
                                 events: inout [CountUpCore.Event]) {
        let confirmedPhase = phase.observe(read.phase, at: time)
        let confirmedTotal = total.observe(read.total.map { Total(phase: read.phase, value: $0) }, at: time)
        let isPlaying = read.phase == .playing || read.phase == .collecting
        let state = isPlaying ? read.round.flatMap { round in read.phase.map { RoundState(phase: $0, round: round) } } : nil
        let confirmedRound = roundState.observe(state, at: time)
        let count = isPlaying ? read.occupied.map { Progress(round: read.round, occupied: $0) } : nil
        let confirmedProgress = progress.observe(count, at: time)

        if activeProfile == nil {
            prepare(read, profileID: profileID, at: time)
            guard preparedProfile == profileID, let confirmedRound, confirmedRound.value.phase == .playing,
                  confirmedRound.value.round == 1, let confirmedProgress, confirmedProgress.value.round == 1,
                  confirmedProgress.value.occupied == 0, confirmedTotal?.value.value == 0 else { return }
            activeProfile = profileID
            preparedProfile = nil
            events.append(event(.start, at: confirmedRound.firstAt))
        }

        if let confirmedPhase, confirmedPhase.value == .finished {
            let finishTotal = confirmedTotal?.value.value
            if finishTotal != nil || time - confirmedPhase.firstAt >= Self.observationGap {
                finish(total: finishTotal, at: time, events: &events)
            }
            return
        }

        if let confirmedRound, confirmedRound.value.phase == .playing, collectingSince != nil,
           confirmedRound.value.round == currentRound + 1 {
            auditCollection(events: &events)
            events.append(event(.collectionCompleted(round: currentRound), at: confirmedRound.firstAt))
            currentRound += 1
            collectingSince = nil
            collectionTotal = nil
            largestOccupied = 0
        }

        acceptPoints(read, isPlaying: isPlaying, at: time, events: &events)
        if isPlaying, let confirmedProgress {
            acceptProgress(confirmedProgress, at: time, events: &events)
        }

        if let confirmedRound, confirmedRound.value.phase == .collecting, confirmedRound.value.round == currentRound {
            if collectingSince == nil {
                collectingSince = time
                events.append(event(.collectionStarted(round: currentRound), at: time))
            }
            if let confirmedTotal { collectionTotal = confirmedTotal }
        }
        if let confirmedTotal, read.phase != .ready {
            if confirmedProgress?.value.round != nil {
                lastTotal = confirmedTotal.value.value
            } else if time - confirmedTotal.firstAt >= Self.observationGap,
                      confirmedTotal.value.value != lastTotal {
                // An isolated total change cannot identify the affected throws.
                lastTotal = confirmedTotal.value.value
                if confirmedTotal.value.value != individuallyScored.reduce(0, +) {
                    events.append(event(.aggregateOnly(round: confirmedRound?.value.round,
                                                       displayedTotal: confirmedTotal.value.value),
                                        at: confirmedTotal.firstAt))
                }
            }
        }
    }

    private mutating func prepare(_ read: CountUpScoreOCR.IndividualRead, profileID: String, at time: UInt64) {
        let initial = read.phase == .ready && read.round == 1 && read.occupied == 0 && read.total == 0
        if let candidate = ready.observe(initial ? profileID : nil, at: time) {
            preparedProfile = candidate.value
        } else if preparedProfile != profileID || (!initial && read.phase != .playing) {
            preparedProfile = nil
        }
        if read.phase == .playing, read.round.map({ $0 != 1 }) == true || read.occupied.map({ $0 > 0 }) == true {
            preparedProfile = nil
        }
    }

    private mutating func acceptProgress(_ sample: Stable<Progress>.Sample, at time: UInt64,
                                         events: inout [CountUpCore.Event]) {
        let progress = sample.value
        guard progress.occupied > 0 else { return }
        if progress.round == currentRound, collectingSince == nil {
            largestOccupied = max(largestOccupied, progress.occupied)
            for slot in 1...progress.occupied {
                let position = CountUpCore.Position(round: currentRound, throwInRound: slot)
                if reported[position] == nil, missing.insert(position).inserted {
                    events.append(event(.throwObserved(order: .known(position), score: .unknown(.notObserved)),
                                        at: sample.firstAt, suffix: String(slot)))
                }
            }
        } else if (progress.round == nil && progress.occupied > largestOccupied) ||
                    progress.round.map({ $0 > currentRound }) == true {
            let key = progress.round ?? currentRound
            guard progress.occupied > (unmatchedProgress[key] ?? 0),
                  time - sample.firstAt >= Self.observationGap else { return }
            unmatchedProgress[key] = progress.occupied
            events.append(event(.throwObserved(order: .unknown(round: progress.round), score: .unknown(.notObserved)),
                                at: sample.firstAt))
        }
    }

    private mutating func acceptPoints(_ read: CountUpScoreOCR.IndividualRead, isPlaying: Bool, at time: UInt64,
                                       events: inout [CountUpCore.Event]) {
        for index in points.indices {
            let value: Points?
            if isPlaying, let round = read.round, index < (read.occupied ?? 0), let number = read.points[index] {
                value = Points(position: .init(round: round, throwInRound: index + 1), value: number)
            } else {
                value = nil
            }
            guard let sample = points[index].observe(value, at: time),
                  sample.value.position.round == currentRound,
                  collectingSince.map({ sample.firstAt < $0 }) != false else { continue }
            let position = sample.value.position
            guard reported[position, default: []].insert(sample.value.value).inserted else { continue }
            events.append(event(.throwObserved(order: .known(position), score: .points(sample.value.value)),
                                at: sample.firstAt, suffix: String(position.throwInRound)))
        }
    }

    private var individuallyScored: [Int] {
        reported.values.compactMap { $0.count == 1 ? $0.first : nil }
    }

    private func auditCollection(events: inout [CountUpCore.Event]) {
        guard let collectionTotal, collectionTotal.value.value != individuallyScored.reduce(0, +) else { return }
        events.append(event(.aggregateOnly(round: currentRound, displayedTotal: collectionTotal.value.value),
                            at: collectionTotal.firstAt, suffix: "collection"))
    }

    private mutating func finish(total: Int?, at time: UInt64, events: inout [CountUpCore.Event]) {
        if collectingSince != nil {
            auditCollection(events: &events)
            if currentRound == CountUpCore.roundCount {
                events.append(event(.collectionCompleted(round: currentRound), at: time))
            }
        }
        if let total, individuallyScored.count < CountUpCore.throwCount,
           total != individuallyScored.reduce(0, +) {
            events.append(event(.aggregateOnly(round: nil, displayedTotal: total), at: time, suffix: "finish"))
        }
        events.append(event(.finish(displayedTotal: total), at: time))
        finished = true
    }

    private func visibility(_ status: CountUpScoreOCR.Status) -> Bool? {
        switch status {
        case .absent: return false
        case .visible: return true
        case .uncertainCoordinates, .unknownLayout, .ambiguousLayout: return nil
        }
    }

    private mutating func resetIndividualReads() {
        preparedProfile = nil
        ready = Stable()
        phase = Stable()
        roundState = Stable()
        progress = Stable()
        points = Array(repeating: Stable(), count: points.count)
    }

    private mutating func resetReads(keepingVisibility: Bool = false) {
        resetIndividualReads()
        total = Stable()
        if !keepingVisibility { screenVisibility = Stable() }
    }

    private func event(_ input: CountUpCore.Input, at time: UInt64, suffix: String = "") -> CountUpCore.Event {
        let kind: String
        switch input {
        case .start: kind = "start"
        case .throwObserved(_, .points): kind = "points"
        case .throwObserved: kind = "missing"
        case .aggregateOnly: kind = "total"
        case .scoreDisplayAvailability: kind = "visibility"
        case .collectionStarted: kind = "collect"
        case .collectionCompleted: kind = "resume"
        case .finish: kind = "finish"
        case .stop: kind = "stop"
        }
        return CountUpCore.Event(gameID: gameID.uuidString,
            evidence: .init(eventID: "score-display/\(kind)/\(time)/\(suffix)", source: .scoringDisplay, observedAt: time),
            input: input)
    }
}
