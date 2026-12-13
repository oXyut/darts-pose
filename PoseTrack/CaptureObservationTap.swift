import Foundation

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
    private var take: UUID?
    private var issued: Int64 = 0
    private var delivered: Int64 = 0
    private var slots: [Int64: Slot] = [:]
    private var incomplete = false
    private var overflowed = false

    init(capacity: Int = 120, sink: @escaping (Event) -> Void) {
        precondition((1...120).contains(capacity))
        self.capacity = capacity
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
        guard let take, !overflowed else { return nil }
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

    func markUncertain(_ stamp: Stamp, _ reason: Indeterminate) {
        guard let take else { return }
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
