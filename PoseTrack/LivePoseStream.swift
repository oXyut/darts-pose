import Foundation

/// Wire and capture-side state for the opt-in Count Up analysis stream.
enum LivePoseStream {
    typealias Tap = CaptureObservationTap

    static let framesPerSecond = 30
    static let estimatorRevision =
        "blazepose-lite-video-cpu/sha256:59929e1d1ee95287735ddd833b19cf4ac46d29bc7afddbbf6753c459690d574a"
    static let packetLimit = 2_048
    private static let frameMagic = Data("PLP1".utf8)
    private static let setupMagic = Data("PLS1".utf8)
    private static let armIndices = 11...16

    enum View: String, Codable { case front, side }

    struct Setup: Codable, Equatable {
        let streamID: UUID
        let recordingID: UUID
        let connectionID: UUID
        let view: View
        let sourceOriginSeconds: Double
        let sourceFramesPerSecond: Int
        let nativeEpoch: Int64
        let basis: Tap.ImageBasis

        var period: Double { 1 / Double(sourceFramesPerSecond) }
        var isValid: Bool {
            (1...120).contains(sourceFramesPerSecond) && sourceOriginSeconds.isFinite
                && sourceOriginSeconds >= 0 && sourceOriginSeconds.ulp < period / 100
                && basis.supportsImagePlaneMetrics && basis.estimatorRevision == estimatorRevision
                && basis.mirrored == false
        }

        func slot(at sourceSeconds: Double) -> Int64? {
            guard sourceSeconds.isFinite, sourceSeconds >= sourceOriginSeconds else { return nil }
            let ideal = (sourceSeconds - sourceOriginSeconds) / period
            let lower = ideal.rounded(.down)
            let index = ideal - lower > 0.5 ? lower + 1 : lower
            guard let result = Int64(exactly: index), result >= 0 else { return nil }
            return result
        }
    }

    /// Sampling and inference timing stay on the source monotonic clock.
    struct Frame: Codable, Equatable {
        let streamID: UUID
        let slot: Int64
        let native: Tap.NativeTime
        let captureSeconds: Double
        let callbackSeconds: Double
        let inferenceStartedSeconds: Double?
        let inferenceFinishedSeconds: Double?
        let sentSeconds: Double
        let disposition: Tap.Disposition

        func isValid(for setup: Setup) -> Bool {
            guard setup.isValid, streamID == setup.streamID, native.scale > 0, native.epoch == setup.nativeEpoch,
                  setup.slot(at: captureSeconds) == slot, captureSeconds >= 0,
                  callbackSeconds.isFinite, sentSeconds.isFinite,
                  captureSeconds <= callbackSeconds, callbackSeconds <= sentSeconds else { return false }
            switch disposition {
            case .pose, .estimatorError, .invalidLandmarks, .noBody:
                guard let start = inferenceStartedSeconds, let end = inferenceFinishedSeconds,
                      start.isFinite, end.isFinite, callbackSeconds <= start, start <= end, end <= sentSeconds
                else { return false }
            case .intentionalSkip, .busySkip, .physicalDrop, .indeterminate:
                guard inferenceStartedSeconds == nil, inferenceFinishedSeconds == nil else { return false }
            }
            guard case .pose(let points) = disposition else { return true }
            return points.count <= armIndices.count && Set(points.map(\.index)).count == points.count
                && points.allSatisfy {
                    armIndices.contains($0.index) && $0.x.isFinite && $0.y.isFinite && $0.z.isFinite
                        && ($0.visibility.map { (0...1).contains($0) } ?? true)
                        && ($0.presence.map { (0...1).contains($0) } ?? true)
                }
        }
    }

    /// Reserved at capture time, completed on the same capture queue; the sender stamps it on its queue.
    struct PendingFrame {
        fileprivate let streamID: UUID
        fileprivate let slot: Int64
        fileprivate let native: Tap.NativeTime
        fileprivate let captureSeconds: Double
        fileprivate let callbackSeconds: Double

        func finish(_ disposition: Tap.Disposition, inference: ClosedRange<Double>? = nil) -> CompletedFrame {
            let outcome: Tap.Disposition
            if case let .pose(points) = disposition {
                outcome = .pose(points.filter { armIndices.contains($0.index) })
            } else {
                outcome = disposition
            }
            return .init(sample: self, inference: inference, disposition: outcome)
        }
    }

    struct CompletedFrame {
        fileprivate let sample: PendingFrame
        fileprivate let inference: ClosedRange<Double>?
        fileprivate let disposition: Tap.Disposition

        func sending(at sourceSeconds: Double) -> Frame {
            .init(streamID: sample.streamID, slot: sample.slot, native: sample.native,
                  captureSeconds: sample.captureSeconds, callbackSeconds: sample.callbackSeconds,
                  inferenceStartedSeconds: inference?.lowerBound, inferenceFinishedSeconds: inference?.upperBound,
                  sentSeconds: sourceSeconds, disposition: disposition)
        }
    }

    struct Capture {
        let setup: Setup
        private var lastReservedSlot: Int64 = -1

        init?(setup: Setup) {
            guard setup.isValid else { return nil }
            self.setup = setup
        }

        mutating func reserve(stamp: Tap.Stamp, callbackSeconds: Double, dropped: Bool = false) -> PendingFrame? {
            guard let native = stamp.native, native.scale > 0, native.epoch == setup.nativeEpoch,
                  let observed = stamp.sourceHostSeconds, observed >= 0, callbackSeconds.isFinite,
                  observed <= callbackSeconds, let slot = setup.slot(at: observed), slot > lastReservedSlot,
                  stamp.imageBasis == setup.basis || (dropped && stamp.imageBasis == nil) else { return nil }
            lastReservedSlot = slot
            return .init(streamID: setup.streamID, slot: slot, native: native,
                         captureSeconds: observed, callbackSeconds: callbackSeconds)
        }
    }

    enum Packet: Equatable {
        case setup(Setup)
        case frame(Frame)
    }

    static func encode(_ packet: Packet) -> Data? {
        let encoder = JSONEncoder()
        let prefix: Data
        let payload: Data?
        switch packet {
        case .setup(let setup):
            guard setup.isValid else { return nil }
            prefix = setupMagic
            payload = try? encoder.encode(setup)
        case .frame(let frame):
            prefix = frameMagic
            payload = try? encoder.encode(frame)
        }
        guard let payload, payload.count <= packetLimit - prefix.count else { return nil }
        return prefix + payload
    }

    static func recognizes(_ bytes: Data) -> Bool {
        bytes.starts(with: frameMagic) || bytes.starts(with: setupMagic)
    }

    static func decode(_ bytes: Data) -> Packet? {
        guard bytes.count <= packetLimit else { return nil }
        let decoder = JSONDecoder()
        if bytes.starts(with: frameMagic),
           let frame = try? decoder.decode(Frame.self, from: Data(bytes.dropFirst(frameMagic.count))) {
            return .frame(frame)
        }
        if bytes.starts(with: setupMagic),
           let setup = try? decoder.decode(Setup.self, from: Data(bytes.dropFirst(setupMagic.count))), setup.isValid {
            return .setup(setup)
        }
        return nil
    }
}
