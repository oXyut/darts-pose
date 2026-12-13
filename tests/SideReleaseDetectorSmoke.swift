import CoreVideo
import Foundation

@main
enum SideReleaseDetectorSmoke {
    typealias Detector = SideReleaseDetector
    typealias Adapter = LivePoseReleaseAdapter
    typealias Tap = CaptureObservationTap

    static let width = 256
    static let height = 80
    static let crop = Detector.Area(x: 4, y: 3, width: 247, height: 72)
    static let search = Detector.Area(x: 10, y: 22, width: 232, height: 42)
    static let anchors = [
        Detector.Area(x: 8, y: 5, width: 12, height: 10),
        Detector.Area(x: 222, y: 5, width: 12, height: 10)
    ]
    static let stride = crop.width * 4 + 8
    static let neutral: (UInt8, UInt8, UInt8) = (110, 110, 110)
    static let hand: (UInt8, UInt8, UInt8) = (55, 115, 175)
    static let shaft: (UInt8, UInt8, UInt8) = (38, 38, 38)
    static let lime: (UInt8, UInt8, UInt8) = (30, 183, 120)

    static let setup = LivePoseStream.Setup(streamID: UUID(), recordingID: UUID(), connectionID: UUID(),
        view: .side, sourceOriginSeconds: 11, sourceFramesPerSecond: 30, nativeEpoch: 8,
        basis: .init(version: 1, width: width, height: height, inputOrientation: "up", mirrored: false,
                     space: "mediapipe-normalized-input-xy", estimatorRevision: LivePoseStream.estimatorRevision))

    struct Options: OptionSet {
        let rawValue: Int
        static let noHandPixels = Self(rawValue: 1 << 0)
        static let noShaft = Self(rawValue: 1 << 1)
        static let noMarker = Self(rawValue: 1 << 2)
        static let secondMarker = Self(rawValue: 1 << 3)
        static let shake = Self(rawValue: 1 << 4)
        static let gapOccluder = Self(rawValue: 1 << 5)
        static let clippedMarker = Self(rawValue: 1 << 6)
        static let failedModel = Self(rawValue: 1 << 7)
        static let fixedMarker = Self(rawValue: 1 << 8)
        static let truncatedPixels = Self(rawValue: 1 << 9)
        static let weakLandmarks = Self(rawValue: 1 << 10)
    }

    static func main() throws {
        try verifyDirect(.right)
        try verifyDirect(.left)
        verifyUnknowns()
        verifyCoreVideoCopy()
        print("Synthetic BGRA side release passed in both directions. Holds, occlusion, shake and stale input were rejected.")
    }

    static func detector(_ direction: Detector.Direction = .right) -> Detector {
        Detector(configuration: configuration(direction), background: background())!
    }

    static func configuration(_ direction: Detector.Direction) -> Detector.Configuration {
        .init(setup: setup, arm: .right, direction: direction, search: search, anchors: anchors,
              markerAreaPixels: 12...40, handMarginPixels: 2, maximumDartLengthPixels: 30)
    }

    static func background() -> Detector.Pixels {
        .init(area: crop, bytesPerRow: stride, bgra: Data(backgroundPixels()))
    }

    static func backgroundPixels() -> [UInt8] {
        var output = [UInt8](repeating: 0, count: stride * crop.height)
        for y in crop.y...crop.bottom {
            for x in crop.x...crop.right {
                let v: UInt8
                if anchors.contains(where: { $0.contains(x, y) }) {
                    v = anchorTone(x, y)
                } else {
                    v = neutral.0
                }
                paint(&output, x: x, y: y, (v, v, v))
            }
        }
        return output
    }

    static func anchorTone(_ x: Int, _ y: Int) -> UInt8 {
        let seed = (UInt64(x) &* 73_856_093) ^ (UInt64(y) &* 19_349_663)
        let spread = (seed ^ (seed >> 11)) &* 2_654_435_761
        return ((spread >> 31) & 1) == 0 ? 36 : 198
    }

    static func paint(_ bytes: inout [UInt8], x: Int, y: Int, _ color: (UInt8, UInt8, UInt8)) {
        let base = (y - crop.y) * stride + (x - crop.x) * 4
        bytes[base] = color.0
        bytes[base + 1] = color.1
        bytes[base + 2] = color.2
        bytes[base + 3] = 255
    }

    static func stamp(_ slot: Int64, nativeValue: Int64? = nil) -> Tap.Stamp {
        .init(native: .init(value: nativeValue ?? slot, scale: 30, epoch: setup.nativeEpoch),
              sourceHostSeconds: setup.sourceOriginSeconds + Double(slot) / 30, imageBasis: setup.basis)
    }

    static func frame(_ phase: Int, direction: Detector.Direction = .right, options: Options = [],
                      streamID: UUID = setup.streamID, slot: Int64? = nil, nativeValue: Int64? = nil) -> Detector.Frame {
        var bytes = backgroundPixels()
        let wrist = [50, 54, 62, 67][phase]
        let marker = options.contains(.clippedMarker) ? search.right - 1
            : options.contains(.fixedMarker) ? 37 : [37, 41, 118, 190][phase]
        func oriented(_ x: Int) -> Int { direction == .right ? x : width - 1 - x }
        func draw(_ x: ClosedRange<Int>, _ y: ClosedRange<Int>, _ color: (UInt8, UInt8, UInt8)) {
            for row in y {
                for column in x { paint(&bytes, x: oriented(column), y: row, color) }
            }
        }
        if phase < 2 && !options.contains(.noShaft) { draw((marker + 2)...(wrist + 7), 34...34, shaft) }
        if !options.contains(.noHandPixels) { draw(wrist...(wrist + 10), 28...38, hand) }
        if !options.contains(.noMarker) { draw((marker - 2)...(marker + 2), 32...36, lime) }
        if options.contains(.secondMarker) { draw(95...99, 43...47, lime) }
        if options.contains(.gapOccluder) { draw(80...82, 29...39, shaft) }
        if options.contains(.shake) {
            for y in anchors[0].y...anchors[0].bottom {
                for x in anchors[0].x...anchors[0].right {
                    let v = anchorTone(x + 1, y)
                    paint(&bytes, x: x, y: y, (v, v, v))
                }
            }
        }
        if options.contains(.truncatedPixels) { bytes.removeLast() }
        let landmarks = [(16, wrist, 34), (18, wrist + 4, 37), (20, wrist + 10, 32), (22, wrist + 8, 36)]
        let pose: [Tap.Point] = options.contains(.failedModel) ? [] : landmarks.map { i, x, y in
            .init(index: i, x: (Float(oriented(x)) + 0.25) / Float(width), y: (Float(y) + 0.25) / Float(height),
                  z: 0, visibility: options.contains(.weakLandmarks) ? 0.5 : 0.99, presence: 0.99)
        }
        return .init(streamID: streamID, stamp: stamp(slot ?? Int64(phase), nativeValue: nativeValue),
                     pixels: .init(area: crop, bytesPerRow: stride, bgra: Data(bytes)), landmarks: pose)
    }

    static func verifyDirect(_ direction: Detector.Direction) throws {
        var det = detector(direction)
        expectUnknown(det.ingest(frame(0, direction: direction)))
        expectUnknown(det.ingest(frame(1, direction: direction)))
        expectUnknown(det.ingest(frame(2, direction: direction)))
        guard case .direct(let transition) = det.ingest(frame(3, direction: direction)) else {
            preconditionFailure("The synthetic shaft must lead to a confirmed separation in \(direction)")
        }
        precondition(transition.lastHeld == stamp(1) && transition.firstSeparated == stamp(2))
        precondition(transition.confirmedAt == stamp(3))
        let encoded = try JSONEncoder().encode(transition)
        let decoded = try JSONDecoder().decode(Detector.Transition.self, from: encoded)
        precondition(decoded == transition)
        let packet = Detector.Transport.encode(transition)!
        precondition(Detector.Transport.recognizes(packet) && Detector.Transport.decode(packet) == transition)
        precondition(Detector.Transport.decode(packet + Data(repeating: 0, count: 2_048)) == nil)

        let scope = ThrowEventMatcher.Scope(gameID: UUID(), recordingID: setup.recordingID)
        let buffer = Adapter.ViewBuffer(scope: scope, setup: setup,
            clock: .init(connectionID: setup.connectionID, remoteMinusMacSeconds: 2,
                         errorSeconds: 0.001, validSourceSeconds: 10...15))!
        let id = UUID()
        guard case .unverified = Adapter.sideRelease(id: id, buffer: buffer, transition: transition,
                validation: nil, arrivalSeconds: 9.3, receiptCutoffUS: 9_400_000) else {
            preconditionFailure("A visual transition without independent calibration cannot enter the matcher")
        }
        let proof = Adapter.SideDetectorValidation(streamID: setup.streamID, detectorRevision: Detector.revision,
                                                   absoluteTimingErrorSeconds: 0.001)
        guard case .candidate(let candidate) = Adapter.sideRelease(id: id, buffer: buffer, transition: transition,
                validation: proof, arrivalSeconds: 9.3, receiptCutoffUS: 9_400_000),
              let range = candidate.capture else {
            preconditionFailure("Synthetic independent calibration must allow a matcher candidate")
        }
        precondition(candidate.id == id && candidate.kind == .release(.side))
        precondition(range.contains(9_033_334) && range.contains(9_066_666) && !range.contains(9_100_000))

        var series = SideReleaseSeries()
        let received = series.record(transition, arrivedAt: 9.3, setup: setup)
        precondition(received != nil && series.record(transition, arrivedAt: 9.31, setup: setup) == nil)
        precondition(series.candidates(buffer: buffer, timing: nil, captureCompatibilityID: "fixture",
                                       cutoffUS: 9_400_000).isEmpty)
        let timing = SideReleaseTiming(detectorRevision: Detector.revision, captureCompatibilityID: "fixture",
            independentReferenceID: "independent-synthetic-clock", basis: setup.basis, maximumTimingErrorSeconds: 0.001)
        precondition(series.candidates(buffer: buffer, timing: timing, captureCompatibilityID: "changed-camera",
                                       cutoffUS: 9_400_000).isEmpty)
        precondition(series.candidates(buffer: buffer, timing: timing, captureCompatibilityID: "fixture",
                                       cutoffUS: 9_250_000).isEmpty)
        let releases = series.candidates(buffer: buffer, timing: timing, captureCompatibilityID: "fixture",
                                          cutoffUS: 9_400_000)
        precondition(releases.count == 1 && releases.first?.capture == range && releases.first?.id == received?.id)
        verifySameThrow(scope: scope, buffer: buffer, releases: releases)

        guard case .late = Adapter.sideRelease(id: id, buffer: buffer, transition: transition,
                validation: proof, arrivalSeconds: 9.5, receiptCutoffUS: 9_400_000) else {
            preconditionFailure("A late direct observation cannot enter the matcher")
        }
        let wrongRevision = Adapter.SideDetectorValidation(streamID: setup.streamID, detectorRevision: "old",
                                                            absoluteTimingErrorSeconds: 0)
        guard case .unverified = Adapter.sideRelease(id: id, buffer: buffer, transition: transition,
                validation: wrongRevision, arrivalSeconds: 9.3, receiptCutoffUS: 9_400_000) else {
            preconditionFailure("The previous detector revision cannot authorize a release")
        }
    }

    static func verifySameThrow(scope: ThrowEventMatcher.Scope, buffer: Adapter.ViewBuffer,
                                releases: [ThrowEventMatcher.Observation]) {
        typealias Match = ThrowEventMatcher
        let board = UUID()
        let impact = Match.Observation(id: UUID(), scope: scope, connectionID: board, kind: .impact,
                                        capture: 9_225_000...9_227_000, receivedAt: 9_250_000)
        let slot = Match.Slot(id: UUID(), disposition: .retained, impactSearch: 9_220_000...9_230_000,
                              displayDeadline: 10_000_000)
        let later = Match.Slot(id: UUID(), disposition: .retained, impactSearch: 9_800_000...9_820_000,
                               displayDeadline: 10_000_000)
        let policy = Match.Policy(flightTime: 100_000...230_000, poseOffsets: -300_000 ... -50_000)!
        let result = Match.match(.init(scope: scope, connections: [.board: .init(id: board, calibratedFrom: 0),
                .side: buffer.connection], slots: [slot, later], observations: [impact] + releases,
                receiptCutoff: 9_400_000, decisionTime: 9_400_000), policy: policy)
        precondition(result.throwsInOrder[0].impact.observation?.id == impact.id)
        precondition(result.throwsInOrder[0].release.observation?.id == releases.first?.id)
        precondition(result.throwsInOrder[1].release.observation == nil)
    }

    static func verifyUnknowns() {
        var polluted = backgroundPixels()
        for x in 30...36 {
            for y in 32...36 { paint(&polluted, x: x, y: y, lime) }
        }
        precondition(Detector(configuration: configuration(.right),
                              background: .init(area: crop, bytesPerRow: stride, bgra: Data(polluted))) == nil)

        for (phase, options, expected) in [
            (2, Options.noHandPixels, Detector.Unknown.handUnclear),
            (2, .noMarker, .flightMissing),
            (2, .secondMarker, .multipleFlights),
            (2, .shake, .unstableBackground),
            (2, .gapOccluder, .trackUnclear),
            (2, .clippedMarker, .flightClipped),
            (2, .failedModel, .handUnclear),
            (2, .truncatedPixels, .invalidFrame),
            (2, .weakLandmarks, .handUnclear),
            (0, .noShaft, .trackUnclear)
        ] {
            var det = detector()
            expectUnknown(det.ingest(frame(phase, options: options)), expected)
        }
        var striped = backgroundPixels()
        for x in anchors[0].x...anchors[0].right {
            for y in anchors[0].y...anchors[0].bottom {
                let v: UInt8 = x.isMultiple(of: 2) ? 36 : 198
                paint(&striped, x: x, y: y, (v, v, v))
            }
        }
        precondition(Detector(configuration: configuration(.right),
                              background: .init(area: crop, bytesPerRow: stride, bgra: Data(striped))) == nil)
        var still = detector()
        for phase in 0..<4 { expectUnknown(still.ingest(frame(phase, options: .fixedMarker))) }
        var single = detector()
        expectUnknown(single.ingest(frame(2)), .collecting)

        var missing = detector()
        expectUnknown(missing.ingest(frame(0)))
        expectUnknown(missing.ingest(frame(1)))
        expectUnknown(missing.ingest(frame(3)), .discontinuity)
        var reversed = detector()
        expectUnknown(reversed.ingest(frame(1)))
        expectUnknown(reversed.ingest(frame(0)), .discontinuity)
        var sameNative = detector()
        expectUnknown(sameNative.ingest(frame(0)))
        expectUnknown(sameNative.ingest(frame(1, nativeValue: 0)), .discontinuity)

        var weakTrack = detector()
        expectUnknown(weakTrack.ingest(frame(0)))
        expectUnknown(weakTrack.ingest(frame(1)))
        expectUnknown(weakTrack.ingest(frame(2, options: .gapOccluder)), .trackUnclear)
        expectUnknown(weakTrack.ingest(frame(3)), .collecting)

        var stale = detector()
        expectUnknown(stale.ingest(frame(0)))
        expectUnknown(stale.ingest(frame(1)))
        expectUnknown(stale.ingest(frame(2, streamID: UUID())), .unrelatedStream)
        expectUnknown(stale.ingest(frame(3)), .discontinuity)
    }

    static func verifyCoreVideoCopy() {
        var source: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         nil, &source) == kCVReturnSuccess)
        let buffer = source!
        precondition(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * rowBytes + x * 4
                base[i] = UInt8(x)
                base[i + 1] = UInt8(y)
                base[i + 2] = 19
                base[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let pixels = Detector.Pixels.copyBGRA(buffer, area: crop, setup: setup)
        precondition(pixels?.area == crop && pixels?.bytesPerRow == crop.width * 4)
        precondition(pixels?.bgra.prefix(4).elementsEqual([4, 3, 19, 255]) == true)
        precondition(pixels?.bgra.dropFirst(crop.width * 4).prefix(4).elementsEqual([4, 4, 19, 255]) == true)
        precondition(Detector.Pixels.copyBGRA(buffer, area: .init(x: width - 1, y: 0, width: 2, height: 3),
                                              setup: setup) == nil)
    }

    static func expectUnknown(_ result: Detector.Result, _ reason: Detector.Unknown? = nil) {
        guard case .unknown(let observed) = result, reason == nil || observed == reason else {
            preconditionFailure("Expected unknown \(String(describing: reason)), got \(result)")
        }
    }
}
