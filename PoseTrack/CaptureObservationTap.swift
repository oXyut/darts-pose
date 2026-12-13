import CoreMedia
import Foundation

/// A half-open window in the source device's host clock. Callback time and
/// MOV presentation duration do not determine frame eligibility.
struct DiagnosticCaptureWindow: Codable, Equatable {
    enum Position { case before, inside, atOrAfterEnd, unmapped }

    let start_host_s: Double
    let end_host_s_exclusive: Double

    init?(start: Double, duration: Double) {
        guard start.isFinite, duration.isFinite, duration > 0,
              (start + duration).isFinite, start + duration > start else { return nil }
        start_host_s = start
        end_host_s_exclusive = start + duration
    }

    func position(of captureHost: Double?) -> Position {
        guard let captureHost, captureHost.isFinite else { return .unmapped }
        if captureHost < start_host_s { return .before }
        if captureHost >= end_host_s_exclusive { return .atOrAfterEnd }
        return .inside
    }
}

/// The capture deadline mapped to the same native clock as the writer's PTS.
struct DiagnosticMovieLimit {
    static let timescale: CMTimeScale = 60_000
    let window: DiagnosticCaptureWindow
    let nativeDeadline: CMTime

    init?(window: DiagnosticCaptureWindow, captureClock: CMClock?) {
        guard let captureClock else { return nil }
        let hostClock = CMClockGetHostTimeClock()
        let hostTime = CMTime(seconds: window.end_host_s_exclusive, preferredTimescale: 1_000_000_000)
        let nativeTime = CMSyncConvertTime(hostTime, from: hostClock, to: captureClock)
        self.init(window: window, nativeDeadline: nativeTime)
    }

    init?(window: DiagnosticCaptureWindow, nativeDeadline: CMTime) {
        guard nativeDeadline.isNumeric, nativeDeadline.seconds.isFinite else { return nil }
        self.window = window
        self.nativeDeadline = nativeDeadline
    }

    func admits(_ pts: CMTime) -> Bool {
        pts.isNumeric && pts.epoch == nativeDeadline.epoch && pts < nativeDeadline
    }

    func end(first: CMTime, last: CMTime, lastDuration: CMTime) -> CMTime? {
        guard admits(first), admits(last), last >= first else { return nil }
        let length = CMTime(seconds: window.end_host_s_exclusive - window.start_host_s,
                            preferredTimescale: Self.timescale)
        let hardEnd = min(nativeDeadline, first + length)
        // Avoid extending the clip after an early stop or a camera stall.
        // If the sample carries no duration, one media tick keeps its PTS intact.
        let tail = lastDuration.isNumeric && lastDuration > .zero
            ? lastDuration : CMTime(value: 1, timescale: Self.timescale)
        let end = min(hardEnd, last + tail)
        return end > last ? end : nil
    }
}

struct DiagnosticCaptureTiming: Codable {
    let window: DiagnosticCaptureWindow
    var rejected_before_start = 0
    var rejected_at_or_after_end = 0
    var rejected_unmapped = 0
    var movie_session_end_native_s: Double?

    mutating func classify(_ captureHost: Double?) -> DiagnosticCaptureWindow.Position {
        let position = window.position(of: captureHost)
        switch position {
        case .before: rejected_before_start += 1
        case .inside: break
        case .atOrAfterEnd: rejected_at_or_after_end += 1
        case .unmapped: rejected_unmapped += 1
        }
        return position
    }
}

/// Capture-side event stream. It is opt-in, performs no I/O, and runs on
/// the caller's serial capture queue. A take boundary is not a disk receipt.
final class CaptureObservationTap {
    struct NativeTime: Codable, Equatable {
        let value: Int64
        let scale: Int32
        let epoch: Int64
    }

    struct ImageBasis: Codable, Equatable {
        let version: Int
        let width: Int
        let height: Int
        /// Orientation supplied to the estimator, not the physical device angle.
        let inputOrientation: String
        /// Physical mirror state stays absent unless the individual frame proves it.
        let mirrored: Bool?
        let space: String
        let estimatorRevision: String

        var supportsImagePlaneMetrics: Bool {
            version == 1 && (1...16_384).contains(width) && (1...16_384).contains(height)
                && inputOrientation == "up" && space == "mediapipe-normalized-input-xy"
                && !estimatorRevision.isEmpty && estimatorRevision.utf8.count <= 160
        }

        /// This measures a 2D projected angle. Normalized z is not metric.
        func imagePlaneAngleDegrees(first: Point, vertex: Point, last: Point) -> Double? {
            guard supportsImagePlaneMetrics else { return nil }
            let ax = (Double(first.x) - Double(vertex.x)) * Double(width)
            let ay = (Double(first.y) - Double(vertex.y)) * Double(height)
            let bx = (Double(last.x) - Double(vertex.x)) * Double(width)
            let by = (Double(last.y) - Double(vertex.y)) * Double(height)
            guard ax.isFinite, ay.isFinite, bx.isFinite, by.isFinite,
                  hypot(ax, ay) > 0, hypot(bx, by) > 0 else { return nil }
            return atan2(abs(ax * by - ay * bx), ax * bx + ay * by) * 180 / .pi
        }
    }

    struct Stamp: Codable, Equatable {
        let native: NativeTime?
        let sourceHostSeconds: Double?
        let imageBasis: ImageBasis?

        init(native: NativeTime?, sourceHostSeconds: Double?, imageBasis: ImageBasis? = nil) {
            self.native = native
            self.sourceHostSeconds = sourceHostSeconds
            self.imageBasis = imageBasis
        }
    }

    struct Point: Codable, Equatable {
        let index: Int
        let x, y, z: Float
        let visibility, presence: Float?
    }

    enum Disposition: Codable, Equatable {
        case pose([Point]), noBody, invalidLandmarks, intentionalSkip, busySkip, estimatorError, physicalDrop
        case indeterminate(Indeterminate)
    }

    enum Indeterminate: Codable, Equatable {
        case malformedCapture, orientationRejected, unfinishedEstimation
        case unknownCaptureDiscontinuity, readAheadCapacity
    }

    enum EndReason: Codable, Equatable { case requested, durationLimit, suspended, interrupted }

    enum Event: Codable, Equatable {
        case began(take: UUID, session: UUID?, orientation: String)
        case frame(take: UUID, sequence: Int64, stamp: Stamp, disposition: Disposition)
        /// Does not imply a count; no placeholder frame or PTS is synthesized.
        case indeterminateSpan(take: UUID, afterSequence: Int64?, stamp: Stamp, reason: Indeterminate)
        case ended(take: UUID, reason: EndReason, observationsIncomplete: Bool)
    }

    enum BodyClassification: Equatable { case pose, noBody, invalidLandmarks }

    struct Ticket {
        fileprivate let take: UUID
        fileprivate let sequence: Int64
    }

    private struct Slot {
        let stamp: Stamp
        var outcome: Disposition?
    }

    private let sink: (Event) -> Void
    private let capacity: Int
    private let diagnosticWindow: DiagnosticCaptureWindow?
    private var take: UUID?
    private var issued: Int64 = 0
    private var delivered: Int64 = 0
    private var slots: [Int64: Slot] = [:]
    private var incomplete = false
    private var overflowed = false

    init(capacity: Int = 120, diagnosticWindow: DiagnosticCaptureWindow? = nil,
         sink: @escaping (Event) -> Void) {
        precondition((1...120).contains(capacity))
        self.capacity = capacity
        self.diagnosticWindow = diagnosticWindow
        self.sink = sink
    }

    func begin(take id: UUID, session: UUID? = nil, orientation: String) {
        guard take == nil else { return }
        take = id
        issued = 0
        delivered = 0
        slots.removeAll(keepingCapacity: true)
        incomplete = false
        overflowed = false
        sink(.began(take: id, session: session, orientation: orientation))
    }

    func reserve(_ stamp: Stamp) -> Ticket? {
        guard let take, admits(stamp), !overflowed else { return nil }
        guard slots.count < capacity, issued < Int64.max else {
            overflowed = true
            markUncertain(stamp, .readAheadCapacity)
            return nil
        }
        let id = issued
        issued += 1
        slots[id] = Slot(stamp: stamp, outcome: nil)
        return Ticket(take: take, sequence: id)
    }

    func resolve(_ ticket: Ticket?, as result: Disposition) {
        guard let ticket, ticket.take == take, var slot = slots[ticket.sequence], slot.outcome == nil else { return }
        if case .indeterminate = result { incomplete = true }
        slot.outcome = result
        slots[ticket.sequence] = slot
        drain()
    }

    private func admits(_ stamp: Stamp) -> Bool {
        guard let window = diagnosticWindow else { return true }
        let position = window.position(of: stamp.sourceHostSeconds)
        if position == .unmapped { noteUnmappedDiagnosticTimestamp() }
        return position == .inside
    }

    /// Record uncertainty at the take level, without inventing a timestamp,
    /// a physical drop, or a span that we cannot place inside the window.
    func noteUnmappedDiagnosticTimestamp() {
        if diagnosticWindow != nil, take != nil { incomplete = true }
    }

    func markUncertain(_ stamp: Stamp, _ reason: Indeterminate) {
        guard let take, admits(stamp) else { return }
        incomplete = true
        sink(.indeterminateSpan(take: take, afterSequence: issued > 0 ? issued - 1 : nil, stamp: stamp, reason: reason))
    }

    func end(_ reason: EndReason) {
        guard let take else { return }
        for key in Array(slots.keys) where slots[key]?.outcome == nil {
            slots[key]?.outcome = .indeterminate(.unfinishedEstimation)
            incomplete = true
        }
        drain()
        sink(.ended(take: take, reason: reason, observationsIncomplete: incomplete || issued == 0))
        self.take = nil
    }

    static func classify(rawCount: Int, validCount: Int) -> BodyClassification {
        if rawCount == 0 { return .noBody }
        return rawCount == 33 && validCount == 33 ? .pose : .invalidLandmarks
    }

    private func drain() {
        guard let take else { return }
        while let slot = slots[delivered], let outcome = slot.outcome {
            sink(.frame(take: take, sequence: delivered, stamp: slot.stamp, disposition: outcome))
            slots.removeValue(forKey: delivered)
            delivered += 1
        }
    }
}
