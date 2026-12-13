import Foundation

@main
struct ThrowEventMatcherSmoke {
    typealias Matcher = ThrowEventMatcher
    typealias Observation = Matcher.Observation
    typealias Slot = Matcher.Slot
    typealias Tick = Matcher.Tick

    private static let scope = Matcher.Scope(gameID: UUID(), recordingID: UUID())
    private static let connections: [Matcher.Source: Matcher.Connection] = [
        .board: .init(id: UUID(), calibratedFrom: 0),
        .front: .init(id: UUID(), calibratedFrom: 100),
        .side: .init(id: UUID(), calibratedFrom: 200),
    ]
    private static let policy = Matcher.Policy(flightTime: 100...160, poseOffsets: (-300)...(-50),
                                              maximumDisplayDelay: 2000)!

    static func main() {
        consecutiveThrowsWithIndependentScores()
        timingBoundariesAndUnknownTime()
        ambiguousAndDuplicateEvidence()
        overlappingFlights()
        cutoffAndDisplayDeadline()
        synchronizationAndScope()
        coverageWithMissingViews()
        print("ThrowEventMatcherSmoke: 7 synthetic scenarios passed")
    }

    private static func consecutiveThrowsWithIndependentScores() {
        // Independent board references have their own bounds and IDs. Score reads arrive separately.
        let references = [slot(1120...1150), slot(1620...1650), slot(2120...2150)]
        let impacts = [
            observation(.impact, 1130...1134, received: 1200),
            observation(.impact, 1628...1632, received: 1740),
            observation(.impact, 2125...2130, received: 2150),
        ]
        let releases = [
            observation(.release(.side), 998...1002, received: 1190),
            observation(.release(.front), 1498...1502, received: 1730),
            observation(.release(.side), 1998...2002, received: 2240),
        ]
        let fronts = [
            observation(.poseWindow(.front), 680...970, received: 980),
            observation(.poseWindow(.front), 1190...1460, received: 1470),
            observation(.poseWindow(.front), 1690...1960, received: 1970),
        ]
        let sides = [
            observation(.poseWindow(.side), 690...960, received: 1170),
            observation(.poseWindow(.side), 1180...1460, received: 1500),
            observation(.poseWindow(.side), 1680...1970, received: 2230),
        ]
        let expected = (0..<3).map { [impacts[$0].id, releases[$0].id, fronts[$0].id, sides[$0].id] }
        let observations = impacts + releases + fronts + sides

        for scores in [[0, 20, 0], [20, 0, 0]] {
            let scoreReads = zip(references, scores).map { (slotID: $0.0.id, score: $0.1) }
            let scoreBySlot = Dictionary(uniqueKeysWithValues: scoreReads.reversed().map { ($0.slotID, $0.score) })
            for delivery in [observations, Array(observations.reversed())] {
                let rows = match(references, delivery).throwsInOrder
                let observed = rows.map { row in
                    [row.impact, row.release, row.front, row.side].compactMap { $0.observation?.id }
                }
                expect(observed == expected, "Wrong association when score or delivery order changed")
                expect(rows.compactMap { scoreBySlot[$0.slot.id] } == scores, "Lost zero-score throw order")
                expect(rows.allSatisfy(\.hasBothViews), "Expected both views of three retained throws")
            }
        }
    }

    private static func timingBoundariesAndUnknownTime() {
        let reference = slot(1100...1160)
        let release = observation(.release(.side), 1000...1000)
        let impact = observation(.impact, 1100...1160)
        let front = observation(.poseWindow(.front), 700...950)
        let side = observation(.poseWindow(.side), 700...950)
        let valid = match([reference], [release, impact, front, side]).throwsInOrder[0]
        expect(valid.hasBothViews && valid.impact.observation?.capture == 1100...1160,
               "Inclusive bounds should preserve the whole uncertainty interval")

        let uncertainRelease = observation(.release(.side), 999...1001)
        let uncertain = match([reference], [uncertainRelease, impact, front, side]).throwsInOrder[0]
        expect(uncertain.release == .ambiguous, "Partially admissible flight time was treated as certain")
        let tooLate = observation(.release(.side), 1160...1160)
        let reversed = match([reference], [tooLate, impact, front, side]).throwsInOrder[0]
        expect(reversed.release == .missing, "Impact cannot precede release")

        let zeroLengthFlight = Matcher.Policy(flightTime: 0...10, poseOffsets: (-3)...0)
        expect(zeroLengthFlight == nil, "Policy must require a positive flight time")
        let unknown = observation(.release(.side), nil)
        let result = match([reference], [unknown, impact, front, side])
        expect(result.throwsInOrder[0].release == .missing && result.rejections.first?.reason == .unknownCapture,
               "An unknown release must remain unknown even with a timed impact or matching posture")

        let preciseImpact = observation(.impact, 1130...1130)
        let nearlyCovered = observation(.poseWindow(.front), 700...951)
        let partial = match([reference], [uncertainRelease, preciseImpact, nearlyCovered, side]).throwsInOrder[0]
        expect(partial.release.observation != nil && partial.front == .ambiguous && !partial.hasBothViews,
               "Pose coverage must include the required window for every feasible release time")
    }

    private static func ambiguousAndDuplicateEvidence() {
        let reference = slot(1120...1150)
        let release = observation(.release(.side), 1000...1000)
        let impact = observation(.impact, 1130...1130)
        let front = observation(.poseWindow(.front), 690...960)
        let side = observation(.poseWindow(.side), 690...960)

        let duplicate = match([reference], [impact, impact, release, front, side])
        expect(duplicate.throwsInOrder[0].impact == .ambiguous &&
               duplicate.rejections.filter { $0.reason == .duplicateID }.count == 2,
               "Duplicate impact ID became a usable candidate")
        let competingRelease = observation(.release(.front), 1020...1020)
        let ambiguousRelease = match([reference], [impact, release, competingRelease, front, side])
        expect(ambiguousRelease.throwsInOrder[0].release == .ambiguous,
               "Selected one release from multiple possible releases")

        let competingFront = observation(.poseWindow(.front), 691...961)
        let ambiguousFront = match([reference], [impact, release, front, competingFront, side]).throwsInOrder[0]
        expect(ambiguousFront.front == .ambiguous && ambiguousFront.side.observation?.id == side.id,
               "Front competition should preserve only the independently matched side")

        let conflictingSlot = slot(1130...1180)
        let sharedImpact = match([reference, conflictingSlot], [impact, release, front, side])
        expect(sharedImpact.throwsInOrder.allSatisfy { $0.impact == .ambiguous },
               "Shared impact was assigned to one of two slots at the inclusive boundary")

        let secondImpact = observation(.impact, 1150...1151)
        let missingSecondSlot = match([reference], [impact, secondImpact, release, front, side])
        expect(missingSecondSlot.throwsInOrder[0].impact == .ambiguous,
               "Overlapping candidate at a slot boundary was promoted to a unique impact")

        let unassignedImpact = observation(.impact, 1155...1156)
        let sharedRelease = match([reference], [impact, unassignedImpact, release, front, side])
        expect(sharedRelease.throwsInOrder[0].release == .ambiguous,
               "Discarding unassigned impacts must not make a competing release unique")

        let unassignedRelease = observation(.release(.side), 1025...1025)
        let broadFront = observation(.poseWindow(.front), 690...983)
        let second = observation(.impact, 1100...1100)
        let sharedWindow = match([slot(1100...1100)], [second, release, unassignedRelease, broadFront, side])
        expect(sharedWindow.throwsInOrder[0].release.observation?.id == release.id &&
               sharedWindow.throwsInOrder[0].front == .ambiguous,
               "One pose window could cover two releases")
    }

    private static func overlappingFlights() {
        let precise = Matcher.Policy(flightTime: 100...100, poseOffsets: (-300)...(-50))!
        let slots = [slot(1100...1100), slot(1200...1200)]
        let observations = [
            observation(.release(.side), 1000...1000),
            observation(.release(.side), 1100...1100),
            observation(.impact, 1100...1100),
            observation(.impact, 1200...1200),
        ]
        let rows = match(slots, observations, policy: precise).throwsInOrder
        expect(rows.allSatisfy { $0.impact.observation != nil && $0.release == .ambiguous },
               "Distinct possible flights that touch must remain unpaired")

        let impactWithoutRelease = observation(.impact, 1050...1050)
        let blocked = match([slots[0]], [observations[0], observations[2], impactWithoutRelease],
                            policy: precise).throwsInOrder[0]
        expect(blocked.release == .ambiguous, "An unpaired impact inside a flight interval must block matching")
    }

    private static func cutoffAndDisplayDeadline() {
        let reference = slot(1120...1150, deadline: 3100)
        let impact = observation(.impact, 1130...1131)
        let release = observation(.release(.side), 1000...1000)
        let front = observation(.poseWindow(.front), 700...950, received: 3000)
        let lateSide = observation(.poseWindow(.side), 700...950, received: 3001)
        let observations = [impact, release, front, lateSide]

        let pending = match([reference], observations, cutoff: 3000, now: 2999)
        expect(pending.throwsInOrder[0].impact == .pending, "Open candidate series was evaluated early")

        let cutoff = match([reference], observations, cutoff: 3000, now: 3100)
        expect(cutoff.throwsInOrder[0].front.observation?.id == front.id &&
               cutoff.throwsInOrder[0].side == .missing &&
               cutoff.rejections.contains { $0.observation.id == lateSide.id && $0.reason == .afterCutoff },
               "Inclusive receipt cutoff accepted a late view or excluded an on-time view")

        let expired = match([reference], observations, cutoff: 3000, now: 3101)
        expect(expired.throwsInOrder[0].impact == .expired && expired.retainedCoverage.total == 1,
               "Expired slot incorrectly disappeared or appeared live")

        let laterSlot = slot(1120...1150, deadline: 4000)
        let boundary = match([laterSlot], observations, cutoff: 3000, now: 3130).throwsInOrder[0]
        let tooLate = match([laterSlot], observations, cutoff: 3000, now: 3131).throwsInOrder[0]
        expect(boundary.impact.observation?.id == impact.id && tooLate.impact == .expired,
               "Deadline must be measured from the earliest possible impact")
    }

    private static func synchronizationAndScope() {
        let reference = slot(1120...1150)
        let impact = observation(.impact, 1130...1130)
        let release = observation(.release(.side), 1000...1000)
        let otherGame = Matcher.Scope(gameID: UUID(), recordingID: scope.recordingID)
        let otherRecording = Matcher.Scope(gameID: scope.gameID, recordingID: UUID())
        let wrongGame = observation(.poseWindow(.front), 690...960, scope: otherGame)
        let wrongRecording = observation(.poseWindow(.front), 690...960, scope: otherRecording)
        let oldFront = observation(.poseWindow(.front), 690...960, connection: UUID(), received: 2400)
        let straddlingCalibration = observation(.poseWindow(.front), 99...960)
        let invalidReceipt = observation(.poseWindow(.front), 690...960, received: 959)
        let result = match([reference], [impact, release, wrongGame, wrongRecording, oldFront,
                                        straddlingCalibration, invalidReceipt])
        expect(result.throwsInOrder[0].front == .missing, "Invalid scope, capture or receipt affected matching")
        expect(result.rejections.map(\.reason) ==
               [.wrongScope, .wrongScope, .inactiveConnection, .beforeCalibration, .invalidTime],
               "Scope, connection and clock rejections must be observable")

        var unsynchronized = connections
        let newSideID = UUID()
        unsynchronized[.side] = .init(id: newSideID, calibratedFrom: nil)
        let early = observation(.release(.side), 1000...1000, connection: newSideID)
        let waiting = match([reference], [impact, release, early], connections: unsynchronized)
        expect(waiting.throwsInOrder[0].release == .missing &&
               waiting.rejections.map(\.reason) == [.inactiveConnection, .unsynchronized],
               "Reconnect cannot accept either delayed old packets or new packets before calibration")

        unsynchronized[.side] = .init(id: newSideID, calibratedFrom: 1000)
        let calibrated = match([reference], [impact, early], connections: unsynchronized)
        expect(calibrated.throwsInOrder[0].release.observation?.id == early.id,
               "Capture at the first calibrated tick must be eligible")
    }

    private static func coverageWithMissingViews() {
        let slots = [slot(1120...1150), slot(1620...1650), slot(nil),
                     slot(nil, disposition: .offBoard), slot(nil, disposition: .bounced),
                     slot(nil, disposition: .unknown)]
        let observations = [
            observation(.impact, 1130...1133), observation(.impact, 1630...1633),
            observation(.release(.side), 1000...1002), observation(.release(.side), 1500...1502),
            observation(.poseWindow(.front), 690...960), observation(.poseWindow(.side), 690...960),
            observation(.poseWindow(.side), 1190...1460),
        ]
        let result = match(slots, observations)
        let rows = result.throwsInOrder
        expect(rows.map { $0.slot.id } == slots.map(\.id), "Missing or off-board throws changed the order")
        expect(rows[1].front == .missing && rows[1].side.observation != nil && rows[2].impact == .missing,
               "Missing front or completely unmeasured throws lost their status")
        expect(result.retainedCoverage.matched == 1 && result.retainedCoverage.total == 3,
               "Coverage must retain independently confirmed throws with one or zero measured views")
    }

    private static func slot(_ search: Matcher.Interval?, deadline: Tick = 4500,
                             disposition: Matcher.Disposition = .retained) -> Slot {
        .init(id: UUID(), disposition: disposition, impactSearch: search, displayDeadline: deadline)
    }

    private static func observation(_ kind: Matcher.Kind, _ capture: Matcher.Interval?,
                                    scope: Matcher.Scope = scope, connection: UUID? = nil,
                                    received: Tick = 2300) -> Observation {
        .init(id: UUID(), scope: scope, connectionID: connection ?? connections[kind.source]!.id,
              kind: kind, capture: capture, receivedAt: received)
    }

    private static func match(_ slots: [Slot], _ observations: [Observation], cutoff: Tick = 2500,
                              now: Tick = 2500, connections: [Matcher.Source: Matcher.Connection] = connections,
                              policy: Matcher.Policy = policy) -> Matcher.Result {
        Matcher.match(.init(scope: scope, connections: connections, slots: slots, observations: observations,
                            receiptCutoff: cutoff, decisionTime: now), policy: policy)
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
        precondition(condition(), "line \(line): \(message)")
    }
}
