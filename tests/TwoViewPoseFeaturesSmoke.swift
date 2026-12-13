import Foundation

@main
enum TwoViewPoseFeaturesSmoke {
    typealias Pose = TwoViewPoseFeatures
    typealias Tap = CaptureObservationTap

    static let throwID = UUID()
    static let frontEpoch = UUID()
    static let sideEpoch = UUID()
    static let basis = Tap.ImageBasis(version: 1, width: 1_920, height: 1_080, inputOrientation: "up",
                                      mirrored: nil, space: "mediapipe-normalized-input-xy",
                                      estimatorRevision: "synthetic")
    static let window = Pose.Window(startSeconds: 0.5, endSeconds: 0.75, displayDeadlineSeconds: 1)
    static let period = 1.0 / 30
    static let reference = 0.5
    static let joints = [
        point(12, 0.4, 0.6), point(14, 0.5, 0.5), point(16, 0.6, 0.6)
    ]

    static func point(_ index: Int, _ x: Float, _ y: Float,
                      visibility: Float? = 0.99, presence: Float? = 0.99) -> Tap.Point {
        .init(index: index, x: x, y: y, z: 500, visibility: visibility, presence: presence)
    }

    static func frame(_ index: Int, time: Double? = nil, arrival: Double = 0.95,
                      role: Pose.ViewRole = .front, throwID: UUID = Self.throwID, epoch: UUID? = nil,
                      raster: Tap.ImageBasis? = Self.basis,
                      pts: Tap.NativeTime? = nil, disposition: Tap.Disposition = .pose(Self.joints)) -> Pose.Observation {
        let native: Tap.NativeTime?
        if disposition == .physicalDrop {
            native = nil
        } else {
            native = pts ?? .init(value: Int64(index), scale: 30, epoch: 0)
        }
        return .init(throwID: throwID, connectionEpoch: epoch ?? (role == .front ? frontEpoch : sideEpoch),
                     sequence: Int64(index), source: .init(native: native, sourceHostSeconds: nil, imageBasis: raster),
                     convertedCaptureSeconds: time ?? reference.addingProduct(Double(index), period),
                     arrivalSeconds: arrival, disposition: disposition)
    }

    static func view(_ role: Pose.ViewRole, _ observations: [Pose.Observation],
                     period: Double = Self.period, reference: Double = Self.reference,
                     raster: Tap.ImageBasis = Self.basis, prep: Double? = 216,
                     rotation: Pose.RasterRotation = .up) -> Pose.ViewInput {
        .init(role: role, connectionEpoch: role == .front ? frontEpoch : sideEpoch,
              schedule: .init(referenceSeconds: reference, periodSeconds: period),
              raster: .init(imageBasis: raster, rotationToUpright: rotation),
              preparationUpperArmPixels: prep, observations: observations)
    }

    static func evaluate(front: Pose.ViewInput? = nil, side: Pose.ViewInput? = nil,
                         arm: Pose.ThrowingArm = .right, window: Pose.Window = Self.window) throws -> Pose.Evaluation {
        try Pose.evaluate(window, throwID: throwID, arm: arm, front: front, side: side)
    }

    static func near(_ measured: Double, _ expected: Double) -> Bool {
        abs(measured - expected) < 0.0001
    }

    static func main() throws {
        try pairedGeometry()
        try preparationAndRotation()
        try expectedCaptureSlots()
        try rejectMissingAndLate()
        try gapAndWindowEdges()
        try landmarkQuality()
        try malformedMetadata()
        print("TwoViewPoseFeaturesSmoke passed (7 scenarios)")
    }

    static func pairedGeometry() throws {
        let front = (0..<8).map { i in
            // The two central values are 0.4 and 0.6; their mean is the window median.
            let height: Float = i < 4 ? 0.08 : 0.12
            let points = [point(12, 0.4, 0.5 + height), joints[1], joints[2]]
            return frame(i, disposition: .pose(points))
        }
        let side = (0..<8).map { frame($0, role: .side) }
        let result = try evaluate(front: view(.front, front), side: view(.side, side, rotation: .clockwise90))
        guard case let .frontRelativeElbowHeight(height) = result.front?.feature,
              case let .sideProjectedElbowDegrees(angle) = result.side?.feature else {
            preconditionFailure("expected both projected features")
        }
        precondition(result.availability == .both)
        precondition(near(height, 0.5))
        // The normalized coordinates form 90 degrees. Scaling to raster pixels gives another angle.
        precondition(near(angle, 2 * atan2(192.0, 108.0) * 180 / .pi))
        precondition(result.front?.quality.expectedCount == 8 && result.front?.quality.validCount == 8)
        precondition(result.side?.quality.slots[7].observation?.source.native?.scale == 30)
    }

    static func preparationAndRotation() throws {
        let resolutions = [(1_920, 1_080), (960, 540)]
        let rotations: [(Pose.RasterRotation, Double)] = [
            (.up, 0.5), (.clockwise90, -192.0 / 216), (.upsideDown, -0.5),
            (.counterclockwise90, 192.0 / 216)
        ]
        // Left arm landmarks drive the chosen arm even in a mirrored view.
        let left = [point(11, 0.4, 0.6), point(13, 0.5, 0.5), point(15, 0.6, 0.6)]
        for (width, height) in resolutions {
            let raster = Tap.ImageBasis(version: basis.version, width: width, height: height,
                                        inputOrientation: basis.inputOrientation, mirrored: true,
                                        space: basis.space, estimatorRevision: basis.estimatorRevision)
            let data = (0..<8).map { frame($0, raster: raster, disposition: .pose(left)) }
            for (rotation, expected) in rotations {
                let input = view(.front, data, raster: raster, prep: Double(width) * 216 / 1_920, rotation: rotation)
                let result = try evaluate(front: input, arm: .left)
                guard case let .frontRelativeElbowHeight(height) = result.front?.feature else {
                    preconditionFailure("expected projected left arm")
                }
                precondition(near(height, expected))
                precondition(result.availability == .frontOnly && result.side == nil)
            }
        }
        let unprepared = try evaluate(front: view(.front, (0..<8).map { frame($0) }, prep: nil),
                                      side: view(.side, (0..<8).map { frame($0, role: .side) }))
        precondition(unprepared.availability == .sideOnly)
        precondition(unprepared.front?.quality.slots[0].result == .failure(.missingPreparationLength))
    }

    static func expectedCaptureSlots() throws {
        let six = (0..<6).map { frame($0, arrival: 0.99) }
        let sparse = try evaluate(front: view(.front, six))
        precondition(sparse.front?.quality.expectedCount == 8)
        precondition(sparse.front?.quality.validFraction == 0.75)
        precondition(sparse.front?.quality.passes == false && sparse.availability == .neither)

        let fifteen = (0..<4).map { frame($0, time: reference + Double($0) / 15) }
        let nativeFifteen = try evaluate(front: view(.front, fifteen, period: 1.0 / 15))
        precondition(nativeFifteen.front?.quality.expectedCount == 4)
        precondition(nativeFifteen.front?.quality.validFraction == 1)
        precondition(nativeFifteen.front?.quality.passes == false)
        let fifteenAgainstThirty = try evaluate(front: view(.front, fifteen))
        precondition(fifteenAgainstThirty.front?.quality.validCount == 4)
        precondition(fifteenAgainstThirty.front?.quality.passes == false)

        let boundary = (0..<11).map { frame($0, time: reference + Double($0) * 0.025, arrival: 1) }
        let ten = try evaluate(front: view(.front, boundary.filter { $0.sequence != 2 && $0.sequence != 6 },
                                           period: 0.025))
        precondition(ten.front?.quality.expectedCount == 10 && ten.front?.quality.validCount == 8)
        precondition(ten.front?.quality.passes == true) // 80%, two periods, arrival at deadline.
        precondition(ten.front?.quality.slots.first?.observation?.convertedCaptureSeconds == window.startSeconds)
        precondition(ten.front?.quality.slots.last?.observation?.sequence == 9) // 0.75 is excluded.
    }

    static func rejectMissingAndLate() throws {
        var observations = (0..<5).map { frame($0) }
        observations += [
            frame(1, time: 0.7, arrival: 0.97), // Same sequence.
            frame(80, time: 0.733, pts: .init(value: 2, scale: 60, epoch: 0)), // Same PTS as sequence 1.
            frame(20, time: 0.5, arrival: 1.01), // A late copy does not replace an on-time frame.
            frame(5, disposition: .physicalDrop),
            frame(6, arrival: 1.01),
            frame(7, arrival: 1.1, epoch: UUID()),
            frame(7, throwID: UUID())
        ]
        let result = try evaluate(front: view(.front, Array(observations.reversed())))
        guard let front = result.front else { preconditionFailure("expected slot diagnostics") }
        precondition(front.wrongThrowCount == 1 && front.wrongEpochCount == 1)
        precondition(front.quality.validCount == 5 && !front.quality.passes)
        precondition(front.quality.slots[5].result == .failure(.notCaptured))
        precondition(front.quality.slots[6].result == .failure(.late))
        precondition(front.quality.slots[7].result == .failure(.missing))
    }

    static func gapAndWindowEdges() throws {
        let slot = 0.037
        let separated = (0..<7).map { frame($0, time: reference + Double($0) * slot) }
        let complete = try evaluate(front: view(.front, separated, period: slot))
        precondition(complete.front?.quality.passes == true)
        for hole in [0, 3, 6] {
            let frames = (0..<7).compactMap { i -> Pose.Observation? in
                guard i != hole else { return nil }
                let delta: Double
                switch (hole, i) {
                case (0, 1), (3, 4): delta = slot * 0.49
                case (3, 2), (6, 5): delta = -slot * 0.49
                default: delta = 0
                }
                let phase = hole == 0 ? 0.02 : 0
                return frame(i, time: reference + phase + Double(i) * slot + delta)
            }
            let phase = hole == 0 ? 0.02 : 0
            let result = try evaluate(front: view(.front, frames, period: slot, reference: reference + phase))
            guard let quality = result.front?.quality else { preconditionFailure("expected quality") }
            precondition(quality.validCount == 6 && quality.expectedCount == 7)
            precondition(quality.maxGapSeconds > 2 * slot && !quality.passes)
        }

        // The halfway assignment has one recipient. A closer frame can occupy that slot,
        // and the halfway frame cannot also satisfy the other slot.
        let half = try evaluate(front: view(.front, [frame(0), frame(8, time: reference + period / 2)]))
        precondition(half.front?.quality.validCount == 1)
        precondition(half.front?.quality.slots[1].result == .failure(.missing))
    }

    static func landmarkQuality() throws {
        let observations = [
            frame(0, disposition: .pose([])),
            frame(1, disposition: .estimatorError),
            frame(2, disposition: .pose(Array(joints.dropLast()))),
            frame(3, disposition: .pose([joints[0], joints[1], point(16, 1.01, 0.6)])),
            frame(4, disposition: .pose([joints[0], joints[1], point(16, 0.6, 0.6, visibility: nil)])),
            frame(5, raster: nil),
            frame(6, disposition: .pose([joints[0], joints[1], point(16, 0.5, 0.5)])),
            frame(7, disposition: .busySkip)
        ]
        let result = try evaluate(front: view(.front, observations))
        precondition(result.front?.quality.slots.map(\.result) == [
            .failure(.noBody), .failure(.estimatorFailed), .failure(.missingJoint), .failure(.cropped),
            .failure(.lowConfidence), .failure(.rasterMismatch), .failure(.invalidLandmarks), .failure(.skipped)
        ])
        precondition(result.front?.quality.validCount == 0)
    }

    static func malformedMetadata() throws {
        let result = try evaluate(front: view(.front, [
            frame(0, pts: .init(value: 0, scale: 0, epoch: 0)), frame(1, time: .nan),
            frame(2, arrival: .infinity), frame(3)
        ]))
        precondition(result.front?.unusableTimestampCount == 3 && result.front?.quality.validCount == 1)
        do {
            _ = try evaluate(front: view(.side, []))
            preconditionFailure("mismatched role")
        } catch Pose.InvalidInput.viewRole {}
        do {
            _ = try evaluate(front: view(.front, [], period: 0))
            preconditionFailure("invalid period")
        } catch Pose.InvalidInput.schedule {}
        do {
            _ = try evaluate(window: .init(startSeconds: 0.75, endSeconds: 0.5, displayDeadlineSeconds: 1))
            preconditionFailure("invalid window")
        } catch Pose.InvalidInput.window {}
    }
}
