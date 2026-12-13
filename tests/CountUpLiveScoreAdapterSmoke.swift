import CoreGraphics
import CoreText
import Foundation

@main
enum CountUpLiveScoreAdapterSmoke {
    typealias OCR = CountUpScoreOCR
    typealias Adapter = CountUpLiveScoreAdapter
    typealias Core = CountUpCore

    static let viewport = CGRect(x: 0.08, y: 0.06, width: 0.86, height: 0.88)
    static let shifted = CGRect(x: 0.17, y: 0.14, width: 0.74, height: 0.76)
    static let phase = region(0.06, 0.05, 0.16, 0.12)
    static let total = region(0.42, 0.05, 0.34, 0.12)
    static let round = region(0.06, 0.28, 0.15, 0.12)
    static let occupied = region(0.35, 0.28, 0.15, 0.12)
    static let slots = [0.06, 0.37, 0.68].map { region($0, 0.57, 0.23, 0.12) }
    static let shade: [OCR.Phase: CGFloat] = [.ready: 0.08, .playing: 0.31, .collecting: 0.58, .finished: 0.88]
    static let profile = OCR.Profile(id: "test-individual", total: total,
        individual: .init(phase: phase, phaseSamples: shade.mapValues(luminancePatch),
                          round: round, occupied: occupied, slots: slots))
    static let aggregate = OCR.Profile(id: "test-total", total: total, individual: nil)

    struct Run {
        let id = UUID()
        var adapter: Adapter
        var core: Core
        var time: UInt64 = 0
        var lastUpdate: Adapter.Update?
        var events: [Core.Event] = []

        init(_ profiles: [OCR.Profile]) {
            adapter = Adapter(gameID: id, ocr: OCR(verifiedProfiles: profiles))
            core = Core(gameID: id.uuidString)
        }

        mutating func step(_ image: CGImage, _ registration: OCR.Registration = location(), count: Int = 3) {
            for _ in 0..<count {
                time += 125_000_000
                guard let update = adapter.observe(image, registration: registration, at: time) else {
                    preconditionFailure("Fixture times should be increasing")
                }
                lastUpdate = update
                for event in update.events {
                    let disposition = core.accept(event)
                    if case .rejected(let reason) = disposition {
                        preconditionFailure("Rejected \(event.input) at \(event.evidence.observedAt): \(reason)")
                    }
                    events.append(event)
                }
            }
        }

        mutating func start() {
            step(frame(.ready, round: 1, occupied: 0, total: 0))
            precondition(adapter.canStart)
            step(frame(.playing, round: 1, occupied: 0, total: 0))
            precondition(core.phase == .receivingThrows(round: 1))
            precondition(core.isScoreDisplayVisible == true)
        }
    }

    static func main() {
        readinessAndGeometry()
        completeGame(first: [0, 20, 20, 20, 0, 0], mismatch: false, recovery: true)
        completeGame(first: [20, 0, 0, 0, 20, 20], mismatch: true, recovery: false)
        unmatchedUpdates()
        partialFinish()
        print("CountUpLiveScoreAdapterSmoke passed")
    }

    static func readinessAndGeometry() {
        let ready = frame(.ready, round: 1, occupied: 0, total: 0, in: shifted)
        var run = Run([profile, aggregate])
        run.step(ready, location(bounds: shifted, error: 0.002), count: 2)
        precondition(!run.adapter.canStart)
        run.step(ready, location(bounds: shifted, error: 0.002), count: 1)
        precondition(run.adapter.canStart)
        run.step(ready, location(bounds: shifted, error: 0.02))
        precondition(!run.adapter.canStart && run.lastUpdate?.status == .uncertainCoordinates)
        run.step(ready, location(ids: [profile.id, aggregate.id]))
        precondition(!run.adapter.canStart && run.lastUpdate?.status == .ambiguousLayout)
        run.step(ready, location(ids: ["unrecognized"]))
        precondition(!run.adapter.canStart && run.lastUpdate?.status == .unknownLayout)
        run.step(frame(.ready, round: 1, occupied: 0, total: 0), location(ids: [aggregate.id]))
        precondition(!run.adapter.canStart && run.core.phase == .waitingForStart)
        precondition(run.lastUpdate?.status == .visible(profileID: aggregate.id, individual: false, unreadable: []))
        run.step(frame(.ready, round: 1, occupied: nil, total: 0))
        precondition(run.lastUpdate?.status == .visible(profileID: profile.id, individual: true, unreadable: [.occupied]))
        precondition(!run.adapter.canStart)
        run.step(frame(.playing, round: 1, occupied: 0, total: 0))
        precondition(run.core.phase == .waitingForStart)
        run.step(frame(.ready, round: 1, occupied: 0, total: 0))
        run.step(frame(.playing, round: 1, occupied: 1, total: 0, points: [0, 0, 0]))
        precondition(run.core.phase == .waitingForStart)

        var empty = Run([])
        empty.step(ready, location(bounds: shifted))
        precondition(empty.lastUpdate?.status == .unknownLayout && !empty.adapter.canStart)
        var duplicate = Run([profile, profile])
        duplicate.step(ready, location(bounds: shifted))
        precondition(duplicate.lastUpdate?.status == .ambiguousLayout && !duplicate.adapter.canStart)
        var overlap = Run([OCR.Profile(id: profile.id, total: round, individual: profile.individual)])
        overlap.step(ready, location(bounds: shifted))
        precondition(overlap.lastUpdate?.status == .uncertainCoordinates && !overlap.adapter.canStart)
        var badMarkers = Run([OCR.Profile(id: profile.id, total: total,
            individual: .init(phase: phase, phaseSamples: shade.mapValues { _ in luminancePatch(0.5) },
                              round: round, occupied: occupied, slots: slots))])
        badMarkers.step(ready, location(bounds: shifted))
        precondition(badMarkers.lastUpdate?.status == .unknownLayout && !badMarkers.adapter.canStart)
    }

    static func completeGame(first: [Int], mismatch: Bool, recovery: Bool) {
        var run = Run([profile, aggregate])
        run.start()
        let expected = first + Array(repeating: 20, count: Core.throwCount - first.count)
        var sum = 0
        for number in 1...Core.roundCount {
            var scores: [Int?] = [0, 0, 0]
            for slot in 1...Core.throwsPerRound {
                let points = expected[(number - 1) * Core.throwsPerRound + slot - 1]
                let wasHidden = recovery && number == 1 && slot == 1
                if wasHidden {
                    run.step(frame(.playing, round: 1, occupied: 0, total: 0), .uncertain)
                    precondition(run.lastUpdate?.status == .uncertainCoordinates && run.core.isScoreDisplayVisible == true)
                    run.step(frame(.playing, round: 1, occupied: 0, total: 0), .absent)
                    precondition(run.lastUpdate?.status == .absent && run.core.isScoreDisplayVisible == false)
                    let independentlyDetected = Core.Event(gameID: run.id.uuidString,
                        evidence: .init(eventID: "throw-detector/1/1", source: .throwDetection, observedAt: run.time),
                        input: .throwObserved(order: .known(.init(round: 1, throwInRound: 1)), score: .unknown(.displayUnavailable)))
                    precondition(run.core.accept(independentlyDetected) == .accepted)
                }
                sum += points
                scores[slot - 1] = points
                if wasHidden {
                    var illegible = scores
                    illegible[slot - 1] = nil
                    run.step(frame(.playing, round: number, occupied: slot, total: sum, points: illegible))
                    precondition(run.lastUpdate?.status == .visible(profileID: profile.id, individual: true,
                                                                   unreadable: [.points(slot: slot)]))
                    precondition(run.core.throwsInOrder.last?.score == .unknown(.displayUnavailable))
                    precondition(run.core.isScoreDisplayVisible == true)
                }
                let current = frame(.playing, round: number, occupied: slot, total: sum, points: scores, in: shifted)
                run.time += 1_000_000_000
                run.step(current, location(bounds: shifted, error: 0.002))
                precondition(run.core.throwsInOrder.count == (number - 1) * Core.throwsPerRound + slot)
                precondition(run.core.throwsInOrder.last?.score.points == points)
                if slot == 1 {
                    let eventCount = run.events.count
                    run.step(current, location(bounds: shifted, error: 0.002))
                    precondition(run.events.count == eventCount)
                }
            }
            precondition(run.core.phase == .roundEnded(round: number))
            run.step(frame(.collecting, round: number, occupied: 3, total: sum, points: scores))
            precondition(run.core.phase == .collecting(round: number))
        }
        run.step(frame(.finished, round: nil, occupied: nil, total: sum + (mismatch ? 1 : 0)))
        precondition(run.core.phase == .finished)
        let first = run.events.first { $0.input == .start }!.evidence.observedAt
        let finish = run.events.last!.evidence.observedAt
        precondition(finish - first > 30_000_000_000)
        precondition(run.core.throwsInOrder.map { $0.score.points } == expected.map(Optional.some))
        precondition(run.core.reportedFinalTotal == sum + (mismatch ? 1 : 0))
        if mismatch {
            precondition(run.core.reconciledTotal == nil)
            precondition(run.core.unmatchedEvents.map(\.reason) == [.finalTotalMismatch(expectedFromThrows: sum, displayed: sum + 1)])
        } else {
            precondition(run.core.reconciledTotal == sum && run.core.unmatchedEvents.isEmpty)
        }
        precondition(run.events.filter { if case .collectionCompleted = $0.input { return true }; return false }.count == 8)
        let late = run.adapter.observe(frame(.playing, round: 1, occupied: 0, total: 0), registration: location(), at: run.time)
        precondition(late == nil)
    }

    static func unmatchedUpdates() {
        var run = Run([profile, aggregate])
        run.start()
        run.step(frame(.playing, round: nil, occupied: nil, total: 40), location(ids: [aggregate.id]))
        precondition(run.core.throwsInOrder.isEmpty && run.core.unmatchedEvents.map(\.reason) == [.aggregateOnly])
        run.step(frame(.playing, round: nil, occupied: 2, total: 40, points: [20, 20]), count: 7)
        precondition(run.core.throwsInOrder.isEmpty)
        precondition(run.core.unmatchedEvents.map(\.reason) == [.aggregateOnly, .unknownThrowOrder])

        var interrupted = Run([profile])
        interrupted.start()
        interrupted.step(frame(.playing, round: 1, occupied: 1, total: 0, points: [0, nil, nil]))
        interrupted.step(frame(.playing, round: 2, occupied: 1, total: 20, points: [20, nil, nil]), count: 7)
        precondition(interrupted.core.phase == .receivingThrows(round: 1))
        precondition(interrupted.core.throwsInOrder.count == 1)
        precondition(interrupted.core.unmatchedEvents.map(\.reason) == [.unknownThrowOrder])
    }

    static func partialFinish() {
        var run = Run([profile])
        run.start()
        run.step(frame(.playing, round: 1, occupied: 2, total: 20, points: [20, nil, nil]))
        run.step(frame(.finished, round: nil, occupied: nil, total: nil), count: 7)
        precondition(run.core.phase == .finished)
        precondition(run.core.reportedFinalTotal == nil && run.core.reconciledTotal == nil)
        precondition(run.core.throwsInOrder.map { $0.score.points } == [20, nil])
    }

    static func region(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> ScoreRegion {
        ScoreRegion(CGRect(x: x, y: y, width: w, height: h))!
    }

    static func location(bounds: CGRect = viewport, ids: Set<String> = [profile.id],
                         error: CGFloat = 0) -> OCR.Registration {
        .located(.init(candidateIDs: ids, bounds: bounds, maximumError: error))
    }

    static func frame(_ phaseValue: OCR.Phase, round roundValue: Int?, occupied occupiedValue: Int?, total totalValue: Int?,
                      points: [Int?] = [nil, nil, nil], in bounds: CGRect = viewport) -> CGImage {
        let width = 960
        let height = 720
        let context = canvas(width: width, height: height)
        func box(_ region: ScoreRegion) -> CGRect {
            let rect = region.rect
            return CGRect(x: (bounds.minX + rect.minX * bounds.width) * CGFloat(width),
                          y: (1 - bounds.minY - rect.maxY * bounds.height) * CGFloat(height),
                          width: rect.width * bounds.width * CGFloat(width),
                          height: rect.height * bounds.height * CGFloat(height))
        }
        context.setFillColor(gray: shade[phaseValue]!, alpha: 1)
        context.fill(box(phase).insetBy(dx: -2, dy: -2))
        let fields = [(round, roundValue), (occupied, occupiedValue), (total, totalValue)] + Array(zip(slots, points))
        for (region, value) in fields {
            guard let value else { continue }
            let rect = box(region)
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, rect.height * 0.86, nil)
            let string = NSAttributedString(string: String(value), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(string)
            let glyphs = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
            context.textPosition = CGPoint(x: rect.midX - glyphs.midX, y: rect.midY - glyphs.midY)
            CTLineDraw(line, context)
        }
        return context.makeImage()!
    }

    static func luminancePatch(_ shade: CGFloat) -> CGImage {
        let context = canvas(width: 80, height: 60)
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        return context.makeImage()!
    }

    static func canvas(width: Int, height: Int) -> CGContext {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }
}
