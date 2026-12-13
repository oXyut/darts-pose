import Foundation

/// Read-only validation of a trace already present in a caller-scoped local
/// folder. This does not acquire media, transfer data, or authenticate a peer.
struct CaptureTraceInspection {
    enum Failure: Error, Equatable { case missingBegin, wrongTake, wrongSession, wrongEpoch, missingView, unverifiedClock, incomplete }

    struct Summary: Equatable {
        let takeID: UUID
        let sessionID: UUID?
        let sourceFrames: Int
        let nativeTimedFrames: Int
        let hostTimedPoseFrames: Int
        let poseFrames: Int
        let imageBasisPoseFrames: Int
        var timingOnlyPoseFrames: Int { poseFrames - imageBasisPoseFrames }
        let knownPhysicalDrops: Int
        let unknownSpans: Int
        let observationsIncomplete: Bool
    }

    struct Association: Equatable {
        let expectedTakeID: UUID
        let expectedSessionID: UUID
        let receiverConnectionEpoch: UUID
        /// The caller supplies the role assigned before this recording.
        let view: ObservationArchive.View?
    }

    struct ClockEvidence {
        let sessionID: UUID
        let takeID: UUID
        let connectionEpoch: UUID
        let sourceReferenceSeconds: Double
        let macReferenceSeconds: Double
        let uncertaintySeconds: Double
    }

    static func read(archive: CaptureTraceArchive, takeID: UUID) throws -> Summary {
        let seal = try archive.verify(takeID: takeID)
        var foundBegin = false, session: UUID?, pose = 0, native = 0, hostPose = 0, basisPose = 0, dropped = 0
        for i in 0..<seal.chunkCount {
            for event in try archive.chunk(takeID: takeID, index: i).records {
                switch event {
                case .began(let id, let started, _):
                    guard id == takeID, !foundBegin else { throw Failure.wrongTake }
                    foundBegin = true
                    session = started
                case .frame(_, _, let stamp, let outcome):
                    if stamp.native != nil { native += 1 }
                    switch outcome {
                    case .pose:
                        pose += 1
                        if stamp.imageBasis?.supportsImagePlaneMetrics == true { basisPose += 1 }
                        if stamp.sourceHostSeconds != nil { hostPose += 1 }
                    case .physicalDrop: dropped += 1
                    default: break
                    }
                default: break
                }
            }
        }
        guard foundBegin else { throw Failure.missingBegin }
        return .init(takeID: takeID, sessionID: session, sourceFrames: Int(seal.frameCount),
                     nativeTimedFrames: native, hostTimedPoseFrames: hostPose, poseFrames: pose, imageBasisPoseFrames: basisPose,
                     knownPhysicalDrops: dropped, unknownSpans: seal.indeterminateSpanCount,
                     observationsIncomplete: seal.observationsIncomplete)
    }

    /// Only establishes that the local data and supplied association can enter
    /// quality analysis. It does not declare live or paired-view accuracy.
    static func requireReanalysisInput(_ summary: Summary, association: Association, clock: ClockEvidence) throws {
        guard summary.takeID == association.expectedTakeID, clock.takeID == summary.takeID else { throw Failure.wrongTake }
        guard summary.sessionID == association.expectedSessionID, clock.sessionID == association.expectedSessionID
        else { throw Failure.wrongSession }
        guard clock.connectionEpoch == association.receiverConnectionEpoch else { throw Failure.wrongEpoch }
        if association.view != .front && association.view != .side { throw Failure.missingView }
        guard clock.sourceReferenceSeconds.isFinite, clock.macReferenceSeconds.isFinite,
              clock.uncertaintySeconds.isFinite, clock.uncertaintySeconds >= 0 else { throw Failure.unverifiedClock }
        guard summary.poseFrames > 0, summary.hostTimedPoseFrames == summary.poseFrames, !summary.observationsIncomplete
        else { throw Failure.incomplete }
    }
}
