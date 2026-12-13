import Foundation

/// Joins observations already converted to the Mac's common monotonic clock.
enum ThrowEventMatcher {
    /// Nonnegative microseconds on the common clock. Capture bounds include synchronization uncertainty.
    typealias Tick = Int64
    typealias Interval = ClosedRange<Tick>

    struct Scope: Equatable {
        let gameID: UUID
        let recordingID: UUID
    }

    enum View: CaseIterable {
        case front, side
    }

    enum Source: Hashable {
        case board, front, side
    }

    struct Connection {
        let id: UUID
        /// First capture tick covered by live calibration. Nil while synchronizing.
        let calibratedFrom: Tick?
    }

    enum Kind: Equatable {
        case impact
        case release(View)
        case poseWindow(View)

        var source: Source {
            switch self {
            case .impact: return .board
            case .release(.front), .poseWindow(.front): return .front
            case .release(.side), .poseWindow(.side): return .side
            }
        }
    }

    struct Observation: Equatable {
        let id: UUID
        let scope: Scope
        let connectionID: UUID
        let kind: Kind
        /// A closed interval for an event, or the usable coverage bounds for a pose window.
        /// Nil preserves an unknown time. Pose/window quality must already have been checked by the caller.
        let capture: Interval?
        let receivedAt: Tick
    }

    enum Disposition {
        case retained, offBoard, bounced, unknown
    }

    struct Slot {
        /// Stable throw identity supplied by the caller. Slots are returned in caller order.
        let id: UUID
        let disposition: Disposition
        /// Independent board search bounds. Nil keeps an unmeasured row. Supply bounds for
        /// every slot that could compete for an impact, including slots with unknown disposition.
        let impactSearch: Interval?
        let displayDeadline: Tick
    }

    struct Policy {
        let flightTime: Interval
        /// Signed offsets of the required pose coverage relative to release.
        let poseOffsets: Interval
        let maximumDisplayDelay: Tick

        init?(flightTime: Interval, poseOffsets: Interval, maximumDisplayDelay: Tick = 2_000_000) {
            guard flightTime.lowerBound > 0, poseOffsets.lowerBound > .min,
                  poseOffsets.upperBound <= 0, maximumDisplayDelay >= 0 else { return nil }
            self.flightTime = flightTime
            self.poseOffsets = poseOffsets
            self.maximumDisplayDelay = maximumDisplayDelay
        }
    }

    struct Batch {
        let scope: Scope
        /// Current connection for each source, including sources still synchronizing.
        let connections: [Source: Connection]
        let slots: [Slot]
        let observations: [Observation]
        /// Inclusive receipt cutoff for the closed candidate series covering these slots.
        /// The caller chooses this after allowing for search coverage and in-flight observations.
        let receiptCutoff: Tick
        let decisionTime: Tick
    }

    enum Decision: Equatable {
        case matched(Observation)
        case pending, missing, ambiguous, expired, blocked

        var observation: Observation? {
            guard case let .matched(observation) = self else { return nil }
            return observation
        }
    }

    struct ThrowResult {
        let slot: Slot
        let impact: Decision
        var release: Decision = .blocked
        var front: Decision = .blocked
        var side: Decision = .blocked

        var hasBothViews: Bool {
            front.observation != nil && side.observation != nil
        }
    }

    enum Rejection: Equatable {
        case wrongScope, inactiveConnection, unsynchronized, beforeCalibration
        case unknownCapture, invalidTime, afterCutoff, duplicateID
    }

    struct RejectedObservation {
        let observation: Observation
        let reason: Rejection
    }

    struct Result {
        let throwsInOrder: [ThrowResult]
        let rejections: [RejectedObservation]

        /// Coverage of time and both views, before any distance or feature acceptance checks.
        var retainedCoverage: (matched: Int, total: Int) {
            let retained = throwsInOrder.filter { $0.slot.disposition == .retained }
            return (retained.filter(\.hasBothViews).count, retained.count)
        }
    }

    /// Evaluates one closed snapshot. The caller owns publication and persistence of earlier decisions.
    static func match(_ batch: Batch, policy: Policy) -> Result {
        var rejections: [RejectedObservation] = []
        let candidates = batch.observations.compactMap { observation -> Candidate? in
            if let reason = rejection(of: observation, in: batch) {
                rejections.append(.init(observation: observation, reason: reason))
                return nil
            }
            guard let capture = observation.capture else { return nil }
            return Candidate(observation: observation, capture: capture)
        }
        let idCounts = Dictionary(grouping: candidates, by: { $0.observation.id }).mapValues(\.count)
        let duplicateCandidates = Set(idCounts.filter { $0.value > 1 }.keys)
        for candidate in candidates where duplicateCandidates.contains(candidate.observation.id) {
            rejections.append(.init(observation: candidate.observation, reason: .duplicateID))
        }
        let duplicateSlots = Dictionary(grouping: batch.slots, by: \.id).mapValues(\.count)
        let impacts = candidates.filter { $0.observation.kind == .impact }
        let releases = candidates.filter {
            if case .release = $0.observation.kind { return true }
            return false
        }
        let impactLinks = Links(left: batch.slots, right: impacts) { slot, impact in
            slot.impactSearch?.overlaps(impact.capture) == true
        }
        let releaseLinks = Links(left: impacts, right: releases) { impact, release in
            policy.flightTime.overlaps(elapsed(from: release.capture, to: impact.capture))
        }
        let views = View.allCases.map { view in
            let windows = candidates.filter { $0.observation.kind == .poseWindow(view) }
            let links = Links(left: releases, right: windows) { release, window in
                possiblyCovers(window.capture, relativeTo: release.capture, offsets: policy.poseOffsets)
            }
            return (view: view, windows: windows, links: links)
        }

        let rows = batch.slots.enumerated().map { index, slot -> ThrowResult in
            if batch.decisionTime > slot.displayDeadline {
                return .init(slot: slot, impact: .expired)
            }
            if batch.decisionTime < batch.receiptCutoff {
                return .init(slot: slot, impact: .pending)
            }
            if duplicateSlots[slot.id, default: 0] > 1 {
                return .init(slot: slot, impact: .ambiguous)
            }

            let (impactDecision, impactIndex) = impactLinks.resolve(
                index, using: impacts, duplicates: duplicateCandidates
            ) { impact in
                slot.impactSearch.map { contains($0, impact.capture) } == true
            }
            guard let impactIndex else { return .init(slot: slot, impact: impactDecision) }
            let impact = impacts[impactIndex].capture
            guard batch.decisionTime - impact.lowerBound <= policy.maximumDisplayDelay else {
                return .init(slot: slot, impact: .expired)
            }

            var row = ThrowResult(slot: slot, impact: impactDecision)
            let (releaseDecision, releaseIndex) = releaseLinks.resolve(
                impactIndex, using: releases, duplicates: duplicateCandidates
            ) { release in
                contains(policy.flightTime, elapsed(from: release.capture, to: impact))
            }
            row.release = releaseDecision
            guard let releaseIndex else { return row }
            let release = releases[releaseIndex].capture
            let flight = release.lowerBound...impact.upperBound
            if overlapsAnotherFlight(flight, impactIndex: impactIndex, releaseLinks: releaseLinks,
                                     impacts: impacts, releases: releases) {
                row.release = .ambiguous
                return row
            }

            for (view, windows, links) in views {
                let (decision, _) = links.resolve(releaseIndex, using: windows, duplicates: duplicateCandidates) { window in
                    window.capture.lowerBound - release.lowerBound <= policy.poseOffsets.lowerBound &&
                    window.capture.upperBound - release.upperBound >= policy.poseOffsets.upperBound
                }
                switch view {
                case .front: row.front = decision
                case .side: row.side = decision
                }
            }
            return row
        }
        return .init(throwsInOrder: rows, rejections: rejections)
    }

    private struct Candidate {
        let observation: Observation
        let capture: Interval
    }

    private struct Links {
        let targets: [[Int]]
        let incoming: [Int]

        init<Left, Right>(left: [Left], right: [Right], possible: (Left, Right) -> Bool) {
            targets = left.map { item in right.indices.filter { possible(item, right[$0]) } }
            var counts = Array(repeating: 0, count: right.count)
            for matches in targets {
                for index in matches { counts[index] += 1 }
            }
            incoming = counts
        }

        /// Check uniqueness in both directions before requiring the entire uncertainty interval to fit.
        func resolve(_ source: Int, using candidates: [Candidate], duplicates: Set<UUID>,
                     definite: (Candidate) -> Bool) -> (Decision, Int?) {
            let matches = targets[source]
            guard let index = matches.first else { return (.missing, nil) }
            let candidate = candidates[index]
            guard matches.count == 1, incoming[index] == 1,
                  !duplicates.contains(candidate.observation.id), definite(candidate) else {
                return (.ambiguous, nil)
            }
            return (.matched(candidate.observation), index)
        }
    }

    private static func rejection(of observation: Observation, in batch: Batch) -> Rejection? {
        guard observation.scope == batch.scope else { return .wrongScope }
        guard let connection = batch.connections[observation.kind.source],
              connection.id == observation.connectionID else { return .inactiveConnection }
        guard let start = connection.calibratedFrom else { return .unsynchronized }
        guard let capture = observation.capture else { return .unknownCapture }
        guard start >= 0, capture.lowerBound >= 0,
              capture.upperBound <= observation.receivedAt else { return .invalidTime }
        guard capture.lowerBound >= start else { return .beforeCalibration }
        guard observation.receivedAt <= min(batch.receiptCutoff, batch.decisionTime) else {
            return .afterCutoff
        }
        return nil
    }

    private static func contains(_ outer: Interval, _ inner: Interval) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }

    private static func elapsed(from earlier: Interval, to later: Interval) -> Interval {
        (later.lowerBound - earlier.upperBound)...(later.upperBound - earlier.lowerBound)
    }

    private static func possiblyCovers(_ window: Interval, relativeTo release: Interval,
                                       offsets: Interval) -> Bool {
        // A feasible release must fit both window edges, and the window must fit the full duration.
        window.lowerBound - release.upperBound <= offsets.lowerBound &&
        window.upperBound - release.lowerBound >= offsets.upperBound &&
        window.upperBound - window.lowerBound >= offsets.upperBound - offsets.lowerBound
    }

    private static func overlapsAnotherFlight(_ flight: Interval, impactIndex: Int, releaseLinks: Links,
                                              impacts: [Candidate], releases: [Candidate]) -> Bool {
        impacts.indices.contains { other in
            guard other != impactIndex else { return false }
            let otherImpact = impacts[other].capture
            if flight.overlaps(otherImpact) { return true }
            return releaseLinks.targets[other].contains { release in
                let possibleFlight = releases[release].capture.lowerBound...otherImpact.upperBound
                return flight.overlaps(possibleFlight)
            }
        }
    }
}
