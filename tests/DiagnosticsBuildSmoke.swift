import Foundation
import CoreGraphics

@main enum DiagnosticsBuildSmoke {
    static func expect(_ value: Bool) { precondition(value) }
    static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let support = LabBuildScope.directory(in: base)
#if POSE_DIAGNOSTICS_BUILD
        precondition(support == base.appendingPathComponent("PoseTrackDiagnostics", isDirectory: true))
        precondition(LabBuildScope.service == "pose-diag-lab")
        precondition(LabBuildScope.keychainService("fixture") == "fixture.diagnostics")
        // Existing regular-build records are a sibling of the diagnostic scope.
        let regular = try CaptureTraceOwner(applicationSupport: base, optedIn: true)
        let existing = try regular.begin(takeID: UUID())
        let diagnostic = try CaptureTraceOwner(applicationSupport: support, optedIn: true)
        expect(try diagnostic.retained().isEmpty)
        let added = try diagnostic.begin(takeID: UUID())
        let stamp = CaptureObservationTap.Stamp(native: nil, sourceHostSeconds: nil)
        let chunk = CaptureTraceArchive.Chunk(schemaVersion: 1, takeID: added.takeID, index: 0, records: [
            .began(take: added.takeID, session: nil, orientation: "synthetic"),
            .indeterminateSpan(take: added.takeID, afterSequence: nil, stamp: stamp, reason: .unknownCaptureDiscontinuity),
            .ended(take: added.takeID, reason: .interrupted, observationsIncomplete: true)
        ])
        try diagnostic.append(chunk, under: added)
        _ = try diagnostic.end(.finished, under: added, expectedChunks: 1)
        let reopened = try CaptureTraceOwner(applicationSupport: support, optedIn: true)
        expect(try reopened.chunk(added, index: 0) == chunk)
        try reopened.discard(added)
        expect(try reopened.retained().isEmpty)
        expect(try regular.retained().map(\.lease) == [existing])
        // No Keychain access. Explicit and inherited credentials still cannot enable AI.
        setenv("POSETRACK_DECISIONS_API_KEY", "sk-syntheticfixture00000000", 1)
        precondition(!DartVisionReview.setSessionKey("sk-syntheticfixture00000000"))
        JevBox.setKey("syntheticfixture0000000000")
        precondition(!DartVisionReview.configured && !JevBox.configured)
        let ctx = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 1200,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = ctx.makeImage()!
        precondition(JevBox.makeRequest([image], instruction: "synthetic", token: "syntheticfixture0000000000") == nil)
        let result = await DartVisionReview.choose([.init(id: "a", description: "fixture")], images: [image], instructions: "synthetic")
        precondition(result == .localInput)
        print("Diagnostics scope: synthetic reopen/delete preserved regular records; discovery, credentials and external-AI rejection passed")
#else
        precondition(support == base)
        precondition(LabBuildScope.service == "pose-sync-lab")
        precondition(LabBuildScope.keychainService("fixture") == "fixture")
        precondition(LabBuildScope.allowsExternalAI)
        print("Regular-build paths and discovery namespace unchanged")
#endif
    }
}
