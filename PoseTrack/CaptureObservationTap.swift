import AVFoundation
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

/// Shared limits for the isolated three-device evidence capture.
enum EvidenceRecordingPolicy {
    static let duration: Double = 720
    static let videoBytes: Int64 = 2_000_000_000
    static let observationsBytes: Int64 = 256_000_000
    static let manifestBytes: Int64 = 1_000_000
    static let videoHeadroom: Int64 = 128 * 1_024 * 1_024
    static let freeFloor: Int64 = 512 * 1_024 * 1_024
    static let videoBitsPerSecond = 8_000_000
    static let maxFrameRate = 30
    static let maxPixels: Int64 = 1920 * 1080
    static let sourcePreflightBytes = videoBytes + observationsBytes + manifestBytes + videoHeadroom + freeFloor
    static let macPreflightBytes = 3 * videoBytes + 3 * observationsBytes + 6 * manifestBytes + videoHeadroom + freeFloor

    enum StorageFailure: String, Codable, Error {
        case lowSpace, videoBudget, observationBudget, manifestBudget, writerFailed, transferLimit
    }

    static func limit(for name: String) -> Int64? {
        switch name {
        case "video.mov", "mac.mov": return videoBytes
        case "landmarks.ndjson": return observationsBytes
        case "run.json", "mac-timing.json": return manifestBytes
        default: return nil
        }
    }

    static func fileBytes(_ url: URL) throws -> Int64 {
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard values[.type] as? FileAttributeType == .typeRegular,
              let size = values[.size] as? NSNumber, size.int64Value >= 0 else { throw StorageFailure.transferLimit }
        return size.int64Value
    }

    static func requireSpace(at directory: URL, bytes: Int64) throws {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let available = attributes[.systemFreeSize] as? NSNumber,
              available.int64Value >= bytes else { throw StorageFailure.lowSpace }
    }

    static func requireTransferable(_ url: URL, name: String) throws -> Int64 {
        let size = try fileBytes(url)
        guard admitsArtifact(name: name, bytes: size) else { throw StorageFailure.transferLimit }
        return size
    }

    static func admitsArtifact(name: String, bytes: Int64) -> Bool {
        guard let limit = limit(for: name) else { return false }
        return bytes >= (name == "landmarks.ndjson" ? 0 : 1) && bytes <= limit
    }

    static func videoCompressionSettings() -> [String: Any] {
        [AVVideoAverageBitRateKey: videoBitsPerSecond, AVVideoExpectedSourceFrameRateKey: maxFrameRate,
         AVVideoMaxKeyFrameIntervalKey: maxFrameRate]
    }

    /// Checks committed bytes while leaving room for in-flight encoder and container output.
    static func validateVideoProgress(_ size: Int64) throws {
        guard size >= 0, size < videoBytes - videoHeadroom else { throw StorageFailure.videoBudget }
    }

    /// Limit the number of accepted video frames independently of the encoder.
    struct FrameBudget {
        private var first: Double?
        private var lastSlot: Int64?

        mutating func admit(at host: Double) -> Bool {
            if first == nil { first = host }
            guard let first, host >= first,
                  let slot = Int64(exactly: ((host - first) * Double(maxFrameRate) + 0.000_001).rounded(.down)),
                  slot < Int64(duration * Double(maxFrameRate)),
                  lastSlot.map({ slot > $0 }) ?? true else { return false }
            lastSlot = slot
            return true
        }
    }
}

extension EvidenceRecordingPolicy {
    struct Offer {
        let run: UUID
        let file: String
        let bytes: Int64
        var name: String { "pt-evidence:\(run.uuidString):\(file):\(bytes)" }

        init(run: UUID, file: String, bytes: Int64) {
            self.run = run
            self.file = file
            self.bytes = bytes
        }

        init?(name: String) {
            let parts = name.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "pt-evidence", let run = UUID(uuidString: String(parts[1])),
                  let bytes = Int64(parts[3]), String(bytes) == parts[3] else { return nil }
            let file = String(parts[2])
            guard ["run.json", "landmarks.ndjson", "video.mov"].contains(file),
                  EvidenceRecordingPolicy.admitsArtifact(name: file, bytes: bytes) else { return nil }
            self.init(run: run, file: file, bytes: bytes)
        }
    }

    /// Writes only an admitted artifact's declared bytes, directly on the destination volume.
    final class IncomingFile {
        let url: URL
        private let offer: Offer
        private var handle: FileHandle?
        private var written: Int64 = 0

        init(directory: URL, offer: Offer) throws {
            guard Offer(name: offer.name) != nil else { throw StorageFailure.transferLimit }
            try requireSpace(at: directory, bytes: freeFloor + offer.bytes)
            self.offer = offer
            url = directory.appendingPathComponent(".incoming-" + UUID().uuidString)
            try Data().write(to: url, options: .withoutOverwriting)
            do { handle = try FileHandle(forWritingTo: url) }
            catch { try? FileManager.default.removeItem(at: url); throw error }
        }

        func append(_ bytes: Data) throws {
            guard let handle, Int64(bytes.count) <= offer.bytes - written else { throw StorageFailure.transferLimit }
            try requireSpace(at: url.deletingLastPathComponent(), bytes: freeFloor + Int64(bytes.count))
            try handle.write(contentsOf: bytes)
            written += Int64(bytes.count)
        }

        func finish() throws {
            guard let handle, written == offer.bytes else { throw StorageFailure.transferLimit }
            try handle.close()
            self.handle = nil
            guard try requireTransferable(url, name: offer.file) == offer.bytes else { throw StorageFailure.transferLimit }
        }

        func discard() {
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: url)
        }

        deinit { discard() }
    }
}
