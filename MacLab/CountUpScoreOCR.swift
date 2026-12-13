import CoreGraphics
import Foundation

/// Calibrated screen fields. The integration supplies the layout witnesses and frame registration.
final class CountUpScoreOCR {
    enum Phase: CaseIterable, Hashable {
        case ready, playing, collecting, finished
    }

    struct IndividualFields {
        let phase: ScoreRegion
        let phaseSamples: [Phase: CGImage]
        let round: ScoreRegion
        /// Explicit number of occupied slots, independent of the displayed points.
        let occupied: ScoreRegion
        let slots: [ScoreRegion]
    }

    struct Profile {
        /// Identifies a particular single-player Count Up display configuration and revision.
        let id: String
        let total: ScoreRegion
        let individual: IndividualFields?
    }

    struct Placement {
        /// Independently observed candidates, before looking at the score digits.
        let candidateIDs: Set<String>
        /// Top-left normalized camera coordinates for the registered display.
        let bounds: CGRect
        /// Upper bound on the registration residual in normalized camera coordinates.
        /// Include any error due to skew or rotation in this bound.
        let maximumError: CGFloat
    }

    enum Registration {
        case absent
        case uncertain
        case located(Placement)
    }

    enum Field: Hashable {
        case phase, round, occupied, total
        case points(slot: Int)
    }

    enum Status: Equatable {
        case absent, uncertainCoordinates, unknownLayout, ambiguousLayout
        case visible(profileID: String, individual: Bool, unreadable: Set<Field>)
    }

    struct IndividualRead {
        let phase: Phase?
        let round: Int?
        let occupied: Int?
        let points: [Int?]
        let total: Int?
    }

    enum Read {
        case individual(IndividualRead)
        case totalOnly(Int?)
    }

    struct Frame {
        let status: Status
        let read: Read?
    }

    private struct KnownProfile {
        let definition: Profile
        let samples: [Phase: [UInt8]]
    }

    private let profiles: [String: [KnownProfile]]
    private let reader = ScoreReader()
    private static let phaseTolerance = 12.0
    private static let sampleEdge = 12

    /// The default catalog is empty. Only pass configurations verified for this scoring display.
    init(verifiedProfiles: [Profile] = []) {
        profiles = Dictionary(grouping: verifiedProfiles.map { profile in
            let samples = profile.individual?.phaseSamples.compactMapValues(Self.luminance) ?? [:]
            return KnownProfile(definition: profile, samples: samples)
        }, by: { $0.definition.id })
    }

    func read(_ image: CGImage, registration: Registration) -> Frame {
        let placement: Placement
        switch registration {
        case .absent: return Frame(status: .absent, read: nil)
        case .uncertain: return Frame(status: .uncertainCoordinates, read: nil)
        case .located(let value): placement = value
        }

        guard !placement.candidateIDs.isEmpty else { return Frame(status: .unknownLayout, read: nil) }
        guard placement.candidateIDs.count == 1, let id = placement.candidateIDs.first else {
            return Frame(status: .ambiguousLayout, read: nil)
        }
        guard !id.isEmpty, let candidates = profiles[id] else {
            return Frame(status: .unknownLayout, read: nil)
        }
        guard candidates.count == 1, let profile = candidates.first else {
            return Frame(status: .ambiguousLayout, read: nil)
        }

        let definition = profile.definition
        let totalRange = 0...(CountUpCore.throwCount * 60)
        guard let individual = definition.individual else {
            guard let crops = Self.crops([definition.total], in: image, placement: placement) else {
                return Frame(status: .uncertainCoordinates, read: nil)
            }
            let total = digit(crops[0], in: totalRange)
            return Frame(status: .visible(profileID: id, individual: false, unreadable: total == nil ? [.total] : []),
                         read: .totalOnly(total))
        }

        guard individual.slots.count == CountUpCore.throwsPerRound,
              profile.samples.count == Phase.allCases.count,
              Self.distinct(profile.samples) else {
            return Frame(status: .unknownLayout, read: nil)
        }
        let regions = [individual.phase, definition.total, individual.round, individual.occupied] + individual.slots
        guard let crops = Self.crops(regions, in: image, placement: placement) else {
            return Frame(status: .uncertainCoordinates, read: nil)
        }

        var unreadable = Set<Field>()
        let sample = Self.luminance(crops[0])
        let matchingPhases = profile.samples.filter { _, reference in
            sample.map { Self.distance($0, reference) <= Self.phaseTolerance } ?? false
        }
        let phase = matchingPhases.count == 1 ? matchingPhases.first?.key : nil
        if phase == nil { unreadable.insert(.phase) }

        let total = digit(crops[1], in: totalRange)
        if total == nil { unreadable.insert(.total) }

        var round: Int?
        var occupied: Int?
        var points = Array<Int?>(repeating: nil, count: individual.slots.count)
        if let phase, phase != .finished {
            round = digit(crops[2], in: 1...CountUpCore.roundCount)
            occupied = digit(crops[3], in: 0...CountUpCore.throwsPerRound)
            if round == nil { unreadable.insert(.round) }
            if occupied == nil { unreadable.insert(.occupied) }
            if let occupied {
                for index in 0..<occupied {
                    points[index] = digit(crops[index + 4], in: 0...60)
                    if points[index] == nil { unreadable.insert(.points(slot: index + 1)) }
                }
            }
        }
        return Frame(status: .visible(profileID: id, individual: true, unreadable: unreadable),
                     read: .individual(IndividualRead(phase: phase, round: round, occupied: occupied,
                                                      points: points, total: total)))
    }

    private func digit(_ crop: CGImage, in range: ClosedRange<Int>) -> Int? {
        reader.read(crop).flatMap { range.contains($0) ? $0 : nil }
    }

    private static func crops(_ regions: [ScoreRegion], in image: CGImage, placement: Placement) -> [CGImage]? {
        let bounds = placement.bounds
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let error = placement.maximumError
        guard [bounds.minX, bounds.minY, bounds.width, bounds.height, error].allSatisfy(\.isFinite),
              error >= 0, bounds.width > 0, bounds.height > 0, unit.contains(bounds) else { return nil }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        // Include outward pixel rounding when checking separation and clipping.
        let marginX = error + 1 / width
        let marginY = error + 1 / height
        var possibleLocations: [CGRect] = []
        var result: [CGImage] = []
        for region in regions {
            let rect = region.rect
            let mapped = CGRect(x: bounds.minX + rect.minX * bounds.width,
                                y: bounds.minY + rect.minY * bounds.height,
                                width: rect.width * bounds.width, height: rect.height * bounds.height)
            let possible = mapped.insetBy(dx: -marginX, dy: -marginY)
            // Reject a registration that could materially move any crop, even if fields are far apart.
            guard marginX <= mapped.width / 10, marginY <= mapped.height / 10,
                  unit.contains(possible), !possibleLocations.contains(where: { $0.intersects(possible) }),
                  let crop = image.cropping(to: CGRect(x: mapped.minX * width, y: mapped.minY * height,
                                                      width: mapped.width * width, height: mapped.height * height)
                                            .integral) else { return nil }
            result.append(crop)
            possibleLocations.append(possible)
        }
        return result
    }

    private static func luminance(_ image: CGImage) -> [UInt8]? {
        let edge = sampleEdge
        guard let context = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8,
                                      bytesPerRow: edge, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let bytes = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: edge, height: edge))
        return Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: edge * edge))
    }

    private static func distance(_ first: [UInt8], _ second: [UInt8]) -> Double {
        Double(zip(first, second).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(first.count)
    }

    private static func distinct(_ samples: [Phase: [UInt8]]) -> Bool {
        Phase.allCases.allSatisfy { phase in
            guard let reference = samples[phase] else { return false }
            return samples.allSatisfy { otherPhase, otherReference in
                otherPhase == phase || distance(reference, otherReference) > 2 * phaseTolerance
            }
        }
    }
}
