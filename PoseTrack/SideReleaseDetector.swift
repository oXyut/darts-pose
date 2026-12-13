import Foundation

/// Looks for a visible shaft joining a lime flight to the hand, followed by a
/// visible gap. Coordinates and the reference image belong to one side-camera setup.
struct SideReleaseDetector {
    typealias Stamp = CaptureObservationTap.Stamp
    typealias Landmark = CaptureObservationTap.Point

    static let revision = "side-lime-shaft-v1"

    struct Area: Equatable {
        let x, y, width, height: Int
        var right: Int { x + width - 1 }
        var bottom: Int { y + height - 1 }

        func fits(width rasterWidth: Int, height rasterHeight: Int) -> Bool {
            x >= 0 && y >= 0 && x < rasterWidth && y < rasterHeight
                && width > 0 && height > 0 && width <= rasterWidth - x && height <= rasterHeight - y
        }

        func contains(_ x: Int, _ y: Int, margin: Int = 0) -> Bool {
            x >= self.x + margin && x <= right - margin && y >= self.y + margin && y <= bottom - margin
        }

        func overlaps(_ other: Area) -> Bool {
            x <= other.right && other.x <= right && y <= other.bottom && other.y <= bottom
        }
    }

    /// A copy of the capture crop only. Its origin stays in full-raster pixels.
    struct Pixels {
        let area: Area
        let bytesPerRow: Int
        let bgra: Data

        func isValid(for setup: LivePoseStream.Setup) -> Bool {
            area.fits(width: setup.basis.width, height: setup.basis.height)
                && area.width * area.height <= 160_000 && bytesPerRow >= area.width * 4
                && bytesPerRow <= setup.basis.width * 4 + 1_024
                && bgra.count == bytesPerRow * area.height
        }
    }

    enum Direction: Int, Codable { case left = -1, right = 1 }
    enum Arm {
        case left, right
        // wrist, pinky, index, thumb in the fixed BlazePose 33-point topology
        var handIndices: [Int] { self == .left ? [15, 17, 19, 21] : [16, 18, 20, 22] }
    }

    struct Configuration {
        let setup: LivePoseStream.Setup
        let arm: Arm
        let direction: Direction
        let search: Area
        /// Two disjoint, textured patches of the fixed background, outside search.
        let anchors: [Area]
        let markerAreaPixels: ClosedRange<Int>
        let handMarginPixels: Int
        /// Conservative upper bound for the whole dart projected into the side raster.
        let maximumDartLengthPixels: Int
    }

    struct Frame {
        let streamID: UUID
        let stamp: Stamp
        let pixels: Pixels
        /// Same-buffer landmarks from the fixed model. Empty on estimator failure.
        let landmarks: [Landmark]
    }

    enum Unknown: Equatable {
        case unrelatedStream, invalidFrame, discontinuity, unstableBackground, handUnclear
        case flightMissing, multipleFlights, flightClipped, flightUnclear, trackUnclear, collecting
    }

    struct Transition: Codable, Equatable {
        let streamID: UUID
        let recordingID: UUID
        let connectionID: UUID
        let lastHeld: Stamp
        let firstSeparated: Stamp
        let confirmedAt: Stamp
    }

    enum Result {
        case unknown(Unknown)
        case direct(Transition)
    }

    private struct Raster {
        let pixels: Pixels
        let bytes: UnsafeBufferPointer<UInt8>

        func offset(_ x: Int, _ y: Int) -> Int {
            (y - pixels.area.y) * pixels.bytesPerRow + (x - pixels.area.x) * 4
        }

        func isLime(_ x: Int, _ y: Int) -> Bool {
            // Same RGB thresholds as the board's persistent lime-flight cue.
            let i = offset(x, y)
            let g = Int(bytes[i + 1])
            return g >= 95 && g - Int(bytes[i + 2]) >= 12 && g - Int(bytes[i]) >= 24
        }

        func difference(from reference: Raster, at x: Int, _ y: Int) -> Int {
            let i = offset(x, y)
            let j = reference.offset(x, y)
            return max(abs(Int(bytes[i]) - Int(reference.bytes[j])),
                       abs(Int(bytes[i + 1]) - Int(reference.bytes[j + 1])),
                       abs(Int(bytes[i + 2]) - Int(reference.bytes[j + 2])))
        }
    }

    private struct Point { let x, y: Int }
    private struct Marker { let center: Point; let bounds: Area; let count: Int }
    private struct Hand { let grip: Point; let bounds: Area }
    private enum Relation { case held, separated }
    private struct Sample {
        let stamp: Stamp
        let marker: Marker
        let hand: Hand
        let relation: Relation
    }
    private enum Inspection {
        case sample(Sample)
        case unknown(Unknown)
    }

    private let config: Configuration
    private let background: Pixels
    private var previousStamp: Stamp?
    private var previousSlot: Int64?
    private var samples: [Sample] = []

    init?(configuration: Configuration, background: Pixels) {
        let c = configuration
        let crop = background.area
        guard c.setup.isValid, c.setup.view == .side, background.isValid(for: c.setup),
              c.search.fits(width: c.setup.basis.width, height: c.setup.basis.height),
              crop.contains(c.search.x, c.search.y), crop.contains(c.search.right, c.search.bottom),
              c.anchors.count == 2,
              c.anchors.allSatisfy({ $0.fits(width: c.setup.basis.width, height: c.setup.basis.height)
                  && (6...48).contains($0.width) && (6...48).contains($0.height)
                  && crop.contains($0.x, $0.y) && crop.contains($0.right, $0.bottom)
                  && !c.search.overlaps($0) }),
              !c.anchors[0].overlaps(c.anchors[1]),
              (3...800).contains(c.markerAreaPixels.lowerBound), c.markerAreaPixels.upperBound <= 800,
              (1...64).contains(c.handMarginPixels), c.maximumDartLengthPixels >= 6,
              c.maximumDartLengthPixels < c.search.width / 2 else { return nil }
        let hasReference = background.bgra.withUnsafeBytes { buffer in
            let raster = Raster(pixels: background, bytes: buffer.bindMemory(to: UInt8.self))
            return c.anchors.allSatisfy { Self.canDetectSmallShifts($0, in: raster) }
                && !Self.containsLime(c.search, in: raster, minimum: c.markerAreaPixels.lowerBound)
        }
        guard hasReference else { return nil }
        config = c
        self.background = background
    }

    mutating func ingest(_ frame: Frame) -> Result {
        guard frame.streamID == config.setup.streamID else { return .unknown(.unrelatedStream) }
        let stamp = frame.stamp
        guard let observed = stamp.sourceHostSeconds, let native = stamp.native,
              native.scale > 0, native.epoch == config.setup.nativeEpoch, stamp.imageBasis == config.setup.basis,
              let slot = config.setup.slot(at: observed) else {
            samples.removeAll(keepingCapacity: true)
            return .unknown(.invalidFrame)
        }
        if let prior = previousStamp, let priorSlot = previousSlot {
            guard slot > priorSlot else {
                samples.removeAll(keepingCapacity: true)
                return .unknown(.discontinuity)
            }
            previousStamp = stamp
            previousSlot = slot
            guard slot - priorSlot == 1, areAdjacent(prior, stamp) else {
                samples.removeAll(keepingCapacity: true)
                return .unknown(.discontinuity)
            }
        } else {
            previousStamp = stamp
            previousSlot = slot
        }
        guard frame.pixels.area == background.area, frame.pixels.isValid(for: config.setup) else {
            samples.removeAll(keepingCapacity: true)
            return .unknown(.invalidFrame)
        }
        let outcome = inspect(frame)
        let sample: Sample
        switch outcome {
        case .sample(let value): sample = value
        case .unknown(let reason):
            samples.removeAll(keepingCapacity: true)
            return .unknown(reason)
        }
        if let previous = samples.last, !sameFlight(previous.marker, sample.marker) {
            samples = sample.relation == .held ? [sample] : []
            return .unknown(.trackUnclear)
        }
        guard sample.relation == .held || !samples.isEmpty else { return .unknown(.collecting) }
        samples.append(sample)
        if samples.count > 4 { samples.removeFirst() }
        guard samples.count == 4, samples[0].relation == .held, samples[1].relation == .held,
              samples[2].relation == .separated, samples[3].relation == .separated else {
            return .unknown(.collecting)
        }
        let first = samples[0], held = samples[1], separated = samples[2], confirmed = samples[3]
        samples.removeAll(keepingCapacity: true)
        let releaseTravel = advance(from: held.marker.center, to: separated.marker.center)
        let confirmedTravel = advance(from: separated.marker.center, to: confirmed.marker.center)
        guard movedWithHand(first, held), releaseTravel >= 2, confirmedTravel >= 2,
              releaseTravel <= confirmedTravel + config.maximumDartLengthPixels / 2,
              releaseTravel > advance(from: held.hand.grip, to: separated.hand.grip) + 2,
              confirmedTravel > advance(from: separated.hand.grip, to: confirmed.hand.grip) else {
            return .unknown(.trackUnclear)
        }
        return .direct(.init(streamID: config.setup.streamID, recordingID: config.setup.recordingID,
                             connectionID: config.setup.connectionID, lastHeld: held.stamp,
                             firstSeparated: separated.stamp, confirmedAt: confirmed.stamp))
    }

    private func areAdjacent(_ a: Stamp, _ b: Stamp) -> Bool {
        guard let first = a.native, let last = b.native,
              let start = a.sourceHostSeconds, let end = b.sourceHostSeconds else { return false }
        let elapsed = end - start
        let nativeElapsed = Double(last.value) / Double(last.scale) - Double(first.value) / Double(first.scale)
        let period = config.setup.period
        return (period * 0.5...period * 1.5).contains(elapsed)
            && nativeElapsed > 0 && abs(elapsed - nativeElapsed) <= period / 10
    }

    private func inspect(_ frame: Frame) -> Inspection {
        background.bgra.withUnsafeBytes { reference in
            frame.pixels.bgra.withUnsafeBytes { raw in
                let baseline = Raster(pixels: background, bytes: reference.bindMemory(to: UInt8.self))
                let image = Raster(pixels: frame.pixels, bytes: raw.bindMemory(to: UInt8.self))
                guard config.anchors.allSatisfy({ isStable($0, frame: image, baseline: baseline) }) else {
                    return .unknown(.unstableBackground)
                }
                guard let hand = visibleHand(frame.landmarks, image: image, baseline: baseline) else {
                    return .unknown(.handUnclear)
                }
                let found = markers(in: image)
                guard found.count == 1, let marker = found.first else {
                    return .unknown(found.isEmpty ? .flightMissing : .multipleFlights)
                }
                guard config.search.contains(marker.bounds.x, marker.bounds.y, margin: 2),
                      config.search.contains(marker.bounds.right, marker.bounds.bottom, margin: 2) else {
                    return .unknown(.flightClipped)
                }
                guard config.markerAreaPixels.contains(marker.count),
                      max(marker.bounds.width, marker.bounds.height) < config.maximumDartLengthPixels else {
                    return .unknown(.flightUnclear)
                }
                let sign = config.direction.rawValue
                let handRear = sign == 1 ? hand.bounds.x : hand.bounds.right
                let handFront = sign == 1 ? hand.bounds.right : hand.bounds.x
                let markerAheadEdge = sign == 1 ? marker.bounds.right : marker.bounds.x
                let markerTrailingEdge = sign == 1 ? marker.bounds.x : marker.bounds.right
                let visibleShaftEnd = advance(from: marker.center, to: hand.grip)
                let relation: Relation
                if (6...config.maximumDartLengthPixels).contains(visibleShaftEnd),
                   corridor(from: markerAheadEdge, to: handRear, marker: marker, hand: hand,
                            image: image, baseline: baseline, shaft: true) {
                    relation = .held
                } else if corridor(from: handFront,
                                   to: markerTrailingEdge - sign * config.maximumDartLengthPixels,
                                   marker: marker, hand: hand, image: image, baseline: baseline, shaft: false) {
                    relation = .separated
                } else {
                    return .unknown(.trackUnclear)
                }
                return .sample(.init(stamp: frame.stamp, marker: marker, hand: hand, relation: relation))
            }
        }
    }

    private func visibleHand(_ landmarks: [Landmark], image: Raster, baseline: Raster) -> Hand? {
        var points: [Point] = []
        for index in config.arm.handIndices {
            let matches = landmarks.filter { $0.index == index }
            guard matches.count == 1, let p = matches.first,
                  (0...1).contains(p.x), (0...1).contains(p.y),
                  let visibility = p.visibility, let presence = p.presence,
                  (0.75...1).contains(visibility), (0.75...1).contains(presence) else { return nil }
            let x = Int(Double(p.x) * Double(config.setup.basis.width))
            let y = Int(Double(p.y) * Double(config.setup.basis.height))
            guard config.search.contains(x, y, margin: 4), !image.isLime(x, y),
                  image.difference(from: baseline, at: x, y) >= 32 else { return nil }
            points.append(.init(x: x, y: y))
        }
        let margin = config.handMarginPixels
        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        guard maxX - minX >= 3, maxY - minY >= 3 else { return nil }
        let bounds = Area(x: minX - margin, y: minY - margin, width: maxX - minX + 2 * margin + 1,
                          height: maxY - minY + 2 * margin + 1)
        guard config.search.contains(bounds.x, bounds.y, margin: 4),
              config.search.contains(bounds.right, bounds.bottom, margin: 4) else { return nil }
        return .init(grip: .init(x: (points[2].x + points[3].x) / 2, y: (points[2].y + points[3].y) / 2),
                     bounds: bounds)
    }

    /// Verify a narrow foreground shaft with clear flanks, or a clear image gap.
    private func corridor(from start: Int, to end: Int, marker: Marker, hand: Hand,
                          image: Raster, baseline: Raster, shaft: Bool) -> Bool {
        let sign = config.direction.rawValue
        let columns = sign * (end - start)
        guard columns >= 5, marker.center.x != hand.grip.x else { return false }
        for step in 2...(columns - 2) {
            let x = start + sign * step
            let fraction = Double(x - marker.center.x) / Double(hand.grip.x - marker.center.x)
            let y = Int((Double(marker.center.y) + Double(hand.grip.y - marker.center.y) * fraction).rounded())
            guard config.search.contains(x, y, margin: 4) else { return false }
            let differences = (-3...3).map { image.difference(from: baseline, at: x, y + $0) }
            guard differences[0] < 20, differences[6] < 20 else { return false }
            if shaft {
                let centerHasShaft = (-1...1).contains {
                    differences[$0 + 3] >= 32 && !image.isLime(x, y + $0)
                }
                if !centerHasShaft { return false }
            } else if differences.contains(where: { $0 >= 20 }) {
                return false
            }
        }
        return true
    }

    private func markers(in image: Raster) -> [Marker] {
        let roi = config.search
        let w = roi.width, h = roi.height
        var mask = [Bool](repeating: false, count: w * h)
        for row in 0..<h {
            for column in 0..<w {
                mask[row * w + column] = image.isLime(roi.x + column, roi.y + row)
            }
        }
        var found: [Marker] = []
        for seed in mask.indices where mask[seed] {
            var queue = [seed]
            mask[seed] = false
            var head = 0, totalX = 0, totalY = 0
            var minX = w, maxX = 0, minY = h, maxY = 0
            while head < queue.count {
                let i = queue[head]
                head += 1
                let x = i % w, y = i / w
                totalX += x
                totalY += y
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                if x > 0 { Self.visit(i - 1, mask: &mask, queue: &queue) }
                if x + 1 < w { Self.visit(i + 1, mask: &mask, queue: &queue) }
                if y > 0 { Self.visit(i - w, mask: &mask, queue: &queue) }
                if y + 1 < h { Self.visit(i + w, mask: &mask, queue: &queue) }
            }
            guard queue.count >= config.markerAreaPixels.lowerBound else { continue }
            found.append(.init(center: .init(x: roi.x + totalX / queue.count, y: roi.y + totalY / queue.count),
                               bounds: .init(x: roi.x + minX, y: roi.y + minY,
                                             width: maxX - minX + 1, height: maxY - minY + 1), count: queue.count))
            if found.count == 2 { break }
        }
        return found
    }

    private static func visit(_ i: Int, mask: inout [Bool], queue: inout [Int]) {
        guard mask[i] else { return }
        mask[i] = false
        queue.append(i)
    }

    private static func containsLime(_ area: Area, in raster: Raster, minimum: Int) -> Bool {
        var hits = 0
        for y in area.y...area.bottom {
            for x in area.x...area.right where raster.isLime(x, y) {
                hits += 1
                if hits >= minimum { return true }
            }
        }
        return false
    }

    private static func canDetectSmallShifts(_ area: Area, in raster: Raster) -> Bool {
        // A patch must distinguish shifts in both axes, including diagonals.
        // Parallel stripes and short repeating patterns are ambiguous anchors.
        for dy in -2...2 {
            for dx in -2...2 where dx != 0 || dy != 0 {
                var compared = 0, different = 0
                for y in area.y...area.bottom {
                    for x in area.x...area.right where area.contains(x + dx, y + dy) {
                        let a = raster.offset(x, y), b = raster.offset(x + dx, y + dy)
                        compared += 1
                        if abs(Int(raster.bytes[a + 1]) - Int(raster.bytes[b + 1])) >= 30 { different += 1 }
                    }
                }
                if different * 4 < compared { return false }
            }
        }
        return true
    }

    private func isStable(_ area: Area, frame: Raster, baseline: Raster) -> Bool {
        var changed = 0, total = 0
        for y in area.y...area.bottom {
            for x in area.x...area.right {
                let d = frame.difference(from: baseline, at: x, y)
                total += d
                if d > 20 { changed += 1 }
            }
        }
        let count = area.width * area.height
        return changed * 10 <= count && total <= count * 10
    }

    private func sameFlight(_ a: Marker, _ b: Marker) -> Bool {
        min(a.count, b.count) * 4 >= max(a.count, b.count) * 3
            && abs(a.bounds.width - b.bounds.width) <= min(a.bounds.width, b.bounds.width) / 2 + 1
            && abs(a.bounds.height - b.bounds.height) <= min(a.bounds.height, b.bounds.height) / 2 + 1
            && abs(a.center.y - b.center.y) <= config.maximumDartLengthPixels
    }

    private func advance(from a: Point, to b: Point) -> Int { config.direction.rawValue * (b.x - a.x) }

    private func movedWithHand(_ a: Sample, _ b: Sample) -> Bool {
        let dx = b.marker.center.x - a.marker.center.x
        let dy = b.marker.center.y - a.marker.center.y
        let hx = b.hand.grip.x - a.hand.grip.x
        let hy = b.hand.grip.y - a.hand.grip.y
        return max(abs(dx), abs(dy)) >= 2 && max(abs(hx), abs(hy)) >= 2
            && max(abs(dx - hx), abs(dy - hy)) <= config.handMarginPixels
    }
}

extension SideReleaseDetector {
    /// Local side-camera preparation captured with the exact deployed raster and settings.
    struct Preparation {
        let basis: CaptureObservationTap.ImageBasis
        let background: Pixels
        let arm: Arm
        let direction: Direction
        let search: Area
        let anchors: [Area]
        let markerAreaPixels: ClosedRange<Int>
        let handMarginPixels: Int
        let maximumDartLengthPixels: Int

        func detector(for setup: LivePoseStream.Setup) -> SideReleaseDetector? {
            guard setup.basis == basis else { return nil }
            return .init(configuration: .init(setup: setup, arm: arm, direction: direction, search: search,
                anchors: anchors, markerAreaPixels: markerAreaPixels, handMarginPixels: handMarginPixels,
                maximumDartLengthPixels: maximumDartLengthPixels), background: background)
        }
    }

    /// Only timing evidence crosses the local authenticated link; the pixels stay on the side device.
    enum Transport {
        private static let magic = Data("PLR1".utf8)

        static func recognizes(_ bytes: Data) -> Bool { bytes.starts(with: magic) }

        static func encode(_ transition: Transition) -> Data? {
            guard let payload = try? JSONEncoder().encode(transition),
                  payload.count <= LivePoseStream.packetLimit - magic.count else { return nil }
            return magic + payload
        }

        static func decode(_ bytes: Data) -> Transition? {
            guard recognizes(bytes), bytes.count <= LivePoseStream.packetLimit else { return nil }
            return try? JSONDecoder().decode(Transition.self, from: Data(bytes.dropFirst(magic.count)))
        }
    }
}
