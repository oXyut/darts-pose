import Foundation

@main enum LiveBoardImpactAdapterSmoke {
    typealias Adapter = LiveBoardImpactAdapter
    typealias Validation = BoardDistanceValidation

    struct Fixture {
        let setup: BoardSetupSnapshot
        let config: LiveImpactConfig
        let empty: ImpactSlice

        let search = 9.99...10.16
        let contactS = 10.087

        init() throws {
            let points = BoardHomography.anchors.map(Self.project) + [Self.project(.init(x: 0, y: 0))]
                + [0.05, 0.105, 0.565, 0.625, 0.94].map { Self.project(.init(x: $0, y: 0)) }
            setup = try BoardSetupSnapshot(calibration: BoardCalibration(points: points, diameterMM: 340),
                                           frameWidth: 240, frameHeight: 180)!
            config = LiveImpactConfig(setup, tipMode: true)!
            let cfg = config
            let prep = (0..<5).map { index in
                Self.frame(9.35 + Double(index) * 0.035, config: cfg)
            }
            empty = LiveImpactEstimator.emptyReference(prep)!
        }

        static func project(_ point: BoardPoint) -> BoardPoint {
            let divisor = 1 + 0.18 * point.x - 0.14 * point.y
            return .init(x: (0.48 + 0.32 * point.x + 0.055 * point.y) / divisor,
                         y: (0.49 - 0.025 * point.x + 0.31 * point.y) / divisor)
        }

        func validation(revision: UUID = UUID()) throws -> Validation.ValidatedCalibration {
            let checks = [BoardPoint(x: 31, y: 40), .init(x: -48, y: 64), .init(x: 72, y: -96)].map {
                Validation.KnownPoint(imagePoint: Self.project(.init(x: $0.x / 170, y: -$0.y / 170)),
                                      locationMM: $0, referenceUncertaintyMM: 0.5)
            }
            return try .init(setup.calibration, revision: revision, knownPoints: checks,
                             maximumKnownPointErrorMM: 10, validatedDistanceErrorBoundMM: 2)
        }

        func adapter(validated: Validation.ValidatedCalibration?) -> Adapter {
            var adapter = Adapter()
            precondition(adapter.install(setup, emptyBoard: empty, validated: validated, at: 9.52) != nil)
            return adapter
        }

        func coordinates(_ point: BoardPoint) -> (x: Int, y: Int) {
            let p = Self.project(point)
            return (Int(p.x * Double(config.width) - config.crop.minX),
                    Int(p.y * Double(config.height) - config.crop.minY))
        }

        func sequence(point: BoardPoint = .init(x: 0.36, y: 0), hasDart: Bool = true,
                      oldOccludes: Bool = false, lights: Bool = false, shift: Bool = false,
                      twoFlights: Bool = false, gap: Bool = false) -> [ImpactSlice] {
            let end = coordinates(point)
            let old = oldOccludes ? (x: end.x + 1, y: end.y + 1) : coordinates(.init(x: -0.33, y: -0.38))
            let gapPattern = [0.029, 0.042, 0.033, 0.037, 0.031]
            var times = [9.57]
            while times.last! < 10.81 { times.append(times.last! + gapPattern[times.count % gapPattern.count]) }
            return times.filter { !gap || !(10.02...10.15).contains($0) }.map { time in
                let changed = time >= contactS
                return Self.frame(time, config: config, shift: changed && shift ? 8 : 0, light: changed && lights ? 28 : 0,
                                  old: old, oldVertical: oldOccludes, new: changed && hasDart ? end : nil, twoFlights: twoFlights)
            }
        }

        static func frame(_ time: Double, config: LiveImpactConfig, shift: Int = 0, light: Int = 0,
                          old: (x: Int, y: Int)? = nil, oldVertical: Bool = false, new: (x: Int, y: Int)? = nil,
                          twoFlights: Bool = false) -> ImpactSlice {
            let count = config.w * config.h
            var pixels = [UInt8](repeating: 255, count: count * 4)
            var gray = [UInt8](repeating: 0, count: count)
            for y in 0..<config.h {
                for x in 0..<config.w {
                    let i = y * config.w + x
                    let fill = ((x + y + shift) / 9).isMultiple(of: 2) ? 44 : 115
                    var color = (fill + light, fill + light, fill + light)
                    if let old {
                        let along = oldVertical ? old.y - y : old.x - x
                        let across = oldVertical ? x - old.x : y - old.y
                        if abs(across) <= 1 && (0...26).contains(along) {
                            color = (184 + light, 32 + light, 22 + light)
                        }
                        if abs(across) <= 2 && (26...31).contains(along) {
                            color = (36 + light, 162 + light, 33 + light)
                        }
                    }
                    if let new {
                        if abs(y - new.y) <= 1 && (new.x - 21...new.x).contains(x) {
                            color = (209 + light, 70 + light, 78 + light)
                        }
                        if abs(y - new.y) <= 2 && (new.x - 31...new.x - 26).contains(x) {
                            color = (43 + light, 188 + light, 35 + light)
                        }
                        if twoFlights && abs(y - new.y - 10) <= 2 && (new.x - 31...new.x - 26).contains(x) {
                            color = (43 + light, 188 + light, 35 + light)
                        }
                    }
                    pixels[i * 4] = UInt8(color.0)
                    pixels[i * 4 + 1] = UInt8(color.1)
                    pixels[i * 4 + 2] = UInt8(color.2)
                    gray[i] = UInt8((54 * color.0 + 183 * color.1 + 19 * color.2) / 256)
                }
            }
            return .init(t: time, pixels: pixels, gray: gray)
        }
    }

    static func main() throws {
        let fixture = try Fixture()
        let validation = try fixture.validation()
        var adapter = fixture.adapter(validated: validation)
        let frames = fixture.sequence()
        guard let impact = adapter.inspect(frames, search: fixture.search) else { fatalError("Visible new flight not found") }
        precondition(impact.firstFrameWithFlightS == frames.first(where: { $0.t >= fixture.contactS })!.t)
        precondition(impact.lastFrameWithoutFlightS == frames.last(where: { $0.t < fixture.contactS })!.t)
        precondition(adapter.inspect(frames, search: fixture.search)?.id == impact.id)

        let scope = ThrowEventMatcher.Scope(gameID: UUID(), recordingID: UUID())
        let connection = UUID()
        let observation = impact.observation(scope: scope, connectionID: connection, receivedAtS: 10.9, timingUncertaintyS: 0.0013)!
        precondition(observation.id == impact.id && observation.connectionID == connection && observation.scope == scope)
        let capture = observation.capture!
        let lower = Double(capture.lowerBound) / 1_000_000
        let upper = Double(capture.upperBound) / 1_000_000
        precondition(abs(lower - (impact.lastFrameWithoutFlightS - 0.0013)) <= 0.0000011)
        precondition(abs(upper - (impact.firstFrameWithFlightS + 0.0013)) <= 0.0000011)
        precondition(lower < impact.lastFrameWithoutFlightS && upper > impact.firstFrameWithFlightS)
        precondition(observation.receivedAt == 10_900_000)
        precondition(impact.observation(scope: scope, connectionID: connection,
                                        receivedAtS: impact.lastFrameWithoutFlightS, timingUncertaintyS: 0) == nil)

        let zoneOnly = adapter.reading(impact, dartsliveHomeScore: 0)
        precondition(zoneOnly.distance.outcome == .zoneCandidate(.inside))
        precondition(zoneOnly.distance.dartsliveHomeScore == 0)

        let tipIndex = closest(to: Fixture.project(.init(x: 0.36, y: 0)), in: impact.review.points)!
        let uncertainty = BoardPoint(x: 0.006, y: 0.006)
        let review = Adapter.ContactReview.visibleContact(candidateID: impact.id, index: tipIndex, imageUncertainty: uncertainty)
        let wrongReview = Adapter.ContactReview.visibleContact(candidateID: UUID(), index: tipIndex, imageUncertainty: uncertainty)
        precondition(adapter.reading(impact, review: wrongReview, dartsliveHomeScore: 4).distance.outcome == .zoneCandidate(.inside))
        let resolved = adapter.reading(impact, review: review, dartsliveHomeScore: 4)
        guard case .confirmedPoint(let measurement) = resolved.distance.outcome else { fatalError("Visible contact withheld") }
        precondition(abs(measurement.distanceMM - 61.2) < 10, "Synthetic distance was \(measurement.distanceMM) mm, points \(impact.review.points)")
        precondition(measurement.uncertaintyMM > 2)
        precondition(resolved.distance.dartsliveHomeScore == 4)

        var provisional = fixture.adapter(validated: nil)
        let provisionalImpact = provisional.inspect(frames, search: fixture.search)!
        let provisionalReview = Adapter.ContactReview.visibleContact(candidateID: provisionalImpact.id, index: tipIndex,
                                                                    imageUncertainty: uncertainty)
        precondition(provisional.reading(provisionalImpact, review: provisionalReview, dartsliveHomeScore: nil).distance.outcome
                     == .noDistance(.calibrationUnvalidated))
        precondition(adapter.reading(nil, dartsliveHomeScore: 0).distance.outcome == .noDistance(.scoreOnly))

        let old = adapter.inspect(fixture.sequence(oldOccludes: true), search: fixture.search)!
        precondition(old.review.before.t < old.firstFrameWithFlightS)
        precondition(!old.review.points.isEmpty, "Old-dart fixture must contain a plausible endpoint")
        for index in old.review.points.indices {
            let oldReview = Adapter.ContactReview.visibleContact(candidateID: old.id, index: index,
                                                                 imageUncertainty: .init(x: 0.05, y: 0.03))
            let result = adapter.reading(old, review: oldReview, dartsliveHomeScore: 20)
            if case .confirmedPoint = result.distance.outcome { fatalError("Old dart overlap produced a distance") }
            precondition(result.distance.dartsliveHomeScore == 20)
        }

        precondition(adapter.inspect(fixture.sequence(hasDart: false, lights: true), search: fixture.search) == nil)
        precondition(adapter.inspect(fixture.sequence(lights: true), search: fixture.search)?.firstFrameWithFlightS
                     == impact.firstFrameWithFlightS)
        precondition(adapter.inspect(fixture.sequence(twoFlights: true), search: fixture.search) == nil)
        precondition(adapter.inspect(fixture.sequence(gap: true), search: fixture.search) == nil)
        precondition(adapter.inspect(Array(frames.reversed()), search: fixture.search) == nil)
        let malformed = ImpactSlice(t: 10.12, pixels: [], gray: [])
        precondition(adapter.inspect(frames + [malformed], search: fixture.search) == nil)

        try testBoundary(fixture, validation: validation)
        try testInvalidations(fixture, adapter: &adapter, impact: impact, review: review, oldValidation: validation)
        print("LiveBoardImpactAdapterSmoke passed")
    }

    private static func closest(to point: BoardPoint, in points: [BoardPoint]) -> Int? {
        points.indices.min { points[$0].distance(point) < points[$1].distance(point) }
    }

    private static func testBoundary(_ fixture: Fixture, validation: Validation.ValidatedCalibration) throws {
        var adapter = fixture.adapter(validated: validation)
        let tripleWire = BoardPoint(x: 0.565, y: 0)
        let wire = adapter.inspect(fixture.sequence(point: tripleWire), search: fixture.search)!
        precondition(wire.zone == nil)
        let decision = adapter.reading(wire, dartsliveHomeScore: 18)
        precondition(decision.distance.outcome == .noDistance(.tipOccluded))
        precondition(decision.dartsliveHomeScore == 18)
        let index = closest(to: Fixture.project(tripleWire), in: wire.review.points)!
        let contact = Adapter.ContactReview.visibleContact(candidateID: wire.id, index: index, imageUncertainty: .init(x: 0.006, y: 0.006))
        let onWire = adapter.reading(wire, review: contact, dartsliveHomeScore: 18)
        guard case .confirmedPoint = onWire.distance.outcome else { fatalError("Verified contact on an inner wire lost its distance") }
        precondition(onWire.dartsliveHomeScore == 18)
        let crossesOuterEdge = Adapter.ContactReview.visibleContact(candidateID: wire.id, index: index,
                                                                    imageUncertainty: .init(x: 0.16, y: 0.02))
        precondition(adapter.reading(wire, review: crossesOuterEdge, dartsliveHomeScore: 6).distance.outcome == .noDistance(.tipOccluded))
    }

    private static func testInvalidations(_ fixture: Fixture, adapter: inout Adapter, impact: Adapter.Candidate,
                                          review: Adapter.ContactReview, oldValidation: Validation.ValidatedCalibration) throws {
        adapter.beganRetrieval(at: 10.85)
        let expired = adapter.reading(impact, review: review, dartsliveHomeScore: 4)
        precondition(expired.distance.outcome == .noDistance(.calibrationExpired))
        precondition(expired.zone == .inside && expired.dartsliveHomeScore == 4)

        let staleClear = Fixture.frame(10.84, config: fixture.config)
        let newClear = Fixture.frame(11.0, config: fixture.config)
        let newValidation = try fixture.validation()
        precondition(adapter.install(fixture.setup, emptyBoard: staleClear, validated: newValidation, at: 11.1) == nil)
        precondition(adapter.install(fixture.setup, emptyBoard: newClear, validated: oldValidation, at: 11.1) == nil)
        precondition(adapter.install(fixture.setup, emptyBoard: newClear, validated: newValidation, at: 11.1) != nil)
        adapter.boardMoved(at: 10.84)
        precondition(adapter.reading(impact, review: review, dartsliveHomeScore: nil).distance.outcome
                     == .noDistance(.calibrationRevisionMismatch))
        precondition(adapter.inspect(fixture.sequence(), search: fixture.search) == nil)

        var moved = fixture.adapter(validated: oldValidation)
        precondition(moved.inspect(fixture.sequence(shift: true), search: fixture.search) == nil)
        precondition(moved.reading(impact, review: review, dartsliveHomeScore: 4).distance.outcome == .noDistance(.boardMoved))

        var betweenThrows = fixture.adapter(validated: oldValidation)
        betweenThrows.observeAlignment(Fixture.frame(10.6, config: fixture.config, shift: 8))
        precondition(betweenThrows.inspect(fixture.sequence(), search: fixture.search) == nil)
    }
}
