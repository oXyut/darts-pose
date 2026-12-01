import AVFoundation
import Foundation

final class Take {
    var info: RunInfo
    private let staging: URL
    private let destination: URL
    private let poseFile: FileHandle
    private let encoder = JSONEncoder()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var closed = false

    init(root: URL, targetFPS: Int, captureFPS: Int, cameraPosition: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date()
        let date = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let name = date + "_" + UUID().uuidString
        let temp = root.appendingPathComponent("." + name, isDirectory: true)
        let final = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        let file = temp.appendingPathComponent("landmarks.ndjson")
        do {
            try Data().write(to: file)
            poseFile = try FileHandle(forWritingTo: file)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        staging = temp
        destination = final
        info = RunInfo(camera_position: cameraPosition, start_utc: now, target_pose_fps: targetFPS, requested_capture_fps: captureFPS, width: 0, height: 0)
    }

    func appendVideo(_ sample: CMSampleBuffer, pts: CMTime, width: Int, height: Int) throws -> Int? {
        info.camera_frames += 1
        if writer == nil {
            let w = try AVAssetWriter(outputURL: staging.appendingPathComponent("video.mov"), fileType: .mov)
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
            ])
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { throw TrackError.writer("エンコーダを追加できません。") }
            w.add(i)
            guard w.startWriting() else { throw w.error ?? TrackError.writer("開始できません。") }
            w.startSession(atSourceTime: pts)
            writer = w; input = i; firstPTS = pts
            info = RunInfo(camera_position: info.camera_position, start_utc: info.start_utc, target_pose_fps: info.target_pose_fps, requested_capture_fps: info.requested_capture_fps,
                           width: width, height: height, camera_frames: 1,
                           camera_dropped: info.camera_dropped)
        }
        guard let writer, let input, let firstPTS else { throw TrackError.badCapture }
        guard writer.status == .writing else { throw writer.error ?? TrackError.writer("書き込み状態が無効です。") }
        guard input.isReadyForMoreMediaData, lastPTS.map({ CMTimeCompare(pts, $0) > 0 }) ?? true else {
            info.video_dropped += 1
            return nil
        }
        guard input.append(sample) else { throw writer.error ?? TrackError.writer("フレームを保存できません。") }
        lastPTS = pts
        let ms = Int((CMTimeSubtract(pts, firstPTS).seconds * 1000).rounded())
        info.video_frames += 1
        info.last_video_ms = ms
        return ms
    }

    func appendPose(_ frame: PoseFrame) throws {
        var data = try encoder.encode(frame)
        data.append(0x0A)
        try poseFile.write(contentsOf: data)
        info.pose_rows += 1
        if !frame.joints.isEmpty { info.pose_detected += 1 }
    }

    func finish(_ complete: @escaping (Result<URL, Error>) -> Void) {
        closePose()
        guard let writer, let input, info.video_frames > 0 else {
            abort()
            complete(.failure(TrackError.noFrames))
            return
        }
        input.markAsFinished()
        writer.finishWriting {
            do {
                guard writer.status == .completed else {
                    throw writer.error ?? TrackError.writer("録画を確定できません。")
                }
                let manifest = JSONEncoder()
                manifest.dateEncodingStrategy = .iso8601
                manifest.outputFormatting = [.prettyPrinted, .sortedKeys]
                try manifest.encode(self.info).write(to: self.staging.appendingPathComponent("run.json"), options: .atomic)
                try FileManager.default.moveItem(at: self.staging, to: self.destination)
                complete(.success(self.destination))
            } catch {
                try? FileManager.default.removeItem(at: self.staging)
                complete(.failure(error))
            }
        }
    }

    private func closePose() {
        if !closed {
            try? poseFile.close()
            closed = true
        }
    }

    func abort() {
        closePose()
        if writer?.status == .writing { writer?.cancelWriting() }
        try? FileManager.default.removeItem(at: staging)
    }
}
