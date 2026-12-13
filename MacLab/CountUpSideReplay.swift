import AVFoundation
import Foundation

/// Reprocesses the side movie and its saved same-frame landmarks without a live clock.
enum CountUpSideReplay {
    struct Region: Codable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var area: SideReleaseDetector.Area { .init(x: x, y: y, width: width, height: height) }
    }

    struct Profile: Codable {
        let revision: String
        let emptyBackgroundAtMovieSeconds: Double
        let crop: Region
        let search: Region
        let anchors: [Region]
        let throwingArm: String
        let forwardDirection: SideReleaseDetector.Direction
        let flightAreaMin: Int
        let flightAreaMax: Int
        let handMarginPixels: Int
        let maximumDartLengthPixels: Int
    }

    struct Replay: Codable {
        let schemaVersion: Int
        let gameID: UUID
        let revision: String
        let sideMovie: String
        let detectorRevision: String
        let decodedFrames: Int
        let framesWithLandmarks: Int
        let candidates: [SideReleaseDetector.Transition]
    }

    private struct RecordedRun: Decodable {
        let coordinate_space: String
        let requested_capture_fps: Int
    }

    private struct Landmarks: Decodable {
        struct Joint: Decodable {
            let i: Int
            let x: Float
            let y: Float
            let z: Float
            let visibility: Float?
            let presence: Float?
        }
        let t_ms: Int
        let joints: [Joint]
    }

    static func run(archive: CountUpEvidence.Archive, profile: Profile) async throws -> Replay {
        let plan = try archive.plan()
        let summary = try archive.summary()
        guard plan.composition.ready, plan.id == summary.id, !profile.revision.isEmpty,
              profile.emptyBackgroundAtMovieSeconds.isFinite, profile.emptyBackgroundAtMovieSeconds >= 0,
              ["left", "right"].contains(profile.throwingArm), profile.flightAreaMin <= profile.flightAreaMax else {
            throw CountUpEvidence.Failure.invalidEvidence
        }
        let side = plan.composition.side
        let movie = side + "-video.mov"
        let landmarks = side + "-landmarks.ndjson"
        let metadata = side + "-run.json"
        guard Set([movie, landmarks, metadata]).isSubset(of: Set(summary.savedFiles)) else {
            throw CountUpEvidence.Failure.invalidEvidence
        }
        let decoder = JSONDecoder()
        let run = try decoder.decode(RecordedRun.self, from: Data(contentsOf: archive.folder.appendingPathComponent(metadata)))
        guard run.coordinate_space.hasPrefix("normalized_unmirrored_"),
              run.requested_capture_fps == LivePoseStream.framesPerSecond else { throw CountUpEvidence.Failure.invalidEvidence }
        let data = try Data(contentsOf: archive.folder.appendingPathComponent(landmarks), options: .mappedIfSafe)
        var poses: [Int: [SideReleaseDetector.Landmark]] = [:]
        var duplicates = Set<Int>()
        for line in data.split(separator: 10) {
            let frame = try decoder.decode(Landmarks.self, from: line)
            if poses[frame.t_ms] != nil { duplicates.insert(frame.t_ms) }
            poses[frame.t_ms] = frame.joints.map {
                .init(index: $0.i, x: $0.x, y: $0.y, z: $0.z, visibility: $0.visibility, presence: $0.presence)
            }
        }
        for time in duplicates { poses.removeValue(forKey: time) }

        let asset = AVURLAsset(url: archive.folder.appendingPathComponent(movie))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1 else { throw CountUpEvidence.Failure.invalidEvidence }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[0],
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        guard reader.canAdd(output) else { throw CountUpEvidence.Failure.invalidEvidence }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CountUpEvidence.Failure.invalidEvidence }
        defer { reader.cancelReading() }

        let stream = UUID()
        var setup: LivePoseStream.Setup?
        var firstPTS: CMTime?
        var detector: SideReleaseDetector?
        var decoded = 0
        var observed = 0
        var candidates: [SideReleaseDetector.Transition] = []
        while let sample = output.copyNextSampleBuffer() {
            let pts = sample.presentationTimeStamp
            guard pts.isNumeric, let pixel = sample.imageBuffer else { continue }
            if firstPTS == nil { firstPTS = pts }
            guard let firstPTS else { continue }
            let time = CMTimeSubtract(pts, firstPTS).seconds
            guard time.isFinite, time >= 0, let ms = Int(exactly: (time * 1_000).rounded()) else { continue }
            decoded += 1
            if setup == nil {
                let basis = CaptureObservationTap.ImageBasis(version: 1, width: CVPixelBufferGetWidth(pixel),
                    height: CVPixelBufferGetHeight(pixel), inputOrientation: "up", mirrored: false,
                    space: "mediapipe-normalized-input-xy", estimatorRevision: LivePoseStream.estimatorRevision)
                setup = .init(streamID: stream, recordingID: plan.id, connectionID: UUID(), view: .side,
                    sourceOriginSeconds: 0, sourceFramesPerSecond: run.requested_capture_fps, nativeEpoch: pts.epoch, basis: basis)
            }
            guard let view = setup else { continue }
            if detector == nil {
                let error = time - profile.emptyBackgroundAtMovieSeconds
                if error < -view.period / 2 { continue }
                guard abs(error) <= view.period / 2,
                      let background = SideReleaseDetector.Pixels.copyBGRA(pixel, area: profile.crop.area, setup: view),
                      let prepared = SideReleaseDetector(configuration: .init(setup: view,
                        arm: profile.throwingArm == "left" ? .left : .right, direction: profile.forwardDirection,
                        search: profile.search.area, anchors: profile.anchors.map(\.area),
                        markerAreaPixels: profile.flightAreaMin...profile.flightAreaMax, handMarginPixels: profile.handMarginPixels,
                        maximumDartLengthPixels: profile.maximumDartLengthPixels), background: background) else {
                    throw CountUpEvidence.Failure.invalidEvidence
                }
                detector = prepared
                continue
            }
            guard let pixels = SideReleaseDetector.Pixels.copyBGRA(pixel, area: profile.crop.area, setup: view) else { continue }
            let points = poses[ms] ?? []
            if !points.isEmpty { observed += 1 }
            let stamp = CaptureObservationTap.Stamp(native: .init(value: pts.value, scale: pts.timescale, epoch: pts.epoch),
                                                     sourceHostSeconds: time, imageBasis: view.basis)
            if case .direct(let transition)? = detector?.ingest(.init(streamID: stream, stamp: stamp,
                                                                      pixels: pixels, landmarks: points)) {
                candidates.append(transition)
            }
        }
        guard reader.status == .completed, detector != nil else { throw reader.error ?? CountUpEvidence.Failure.invalidEvidence }
        let result = Replay(schemaVersion: 1, gameID: plan.id, revision: profile.revision, sideMovie: movie,
            detectorRevision: SideReleaseDetector.revision, decodedFrames: decoded, framesWithLandmarks: observed, candidates: candidates)
        try archive.storage.store(result, at: archive.folder.appendingPathComponent("replay", isDirectory: true)
            .appendingPathComponent("side-" + UUID().uuidString + ".json"))
        return result
    }
}
