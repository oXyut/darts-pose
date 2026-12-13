import Foundation

@main enum DiagnosticsProbePolicySmoke {
    static func main() throws {
        let measurement = ThreeCapturePurpose.measurement
        let probe = ThreeCapturePurpose.observationDiagnostics
        let game = ThreeCapturePurpose.countUp
        let evidence = ThreeCapturePurpose.countUpEvidence
        precondition(evidence.automaticStopSeconds == nil)
        precondition(evidence.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: false,
                                        macObservationOptIn: false, countUpReady: true))
        precondition(!evidence.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: true,
                                         macObservationOptIn: true, sourcesReady: true, countUpReady: true))
        precondition(!evidence.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: false,
                                         macObservationOptIn: false, countUpReady: false))
        precondition(game.automaticStopSeconds == nil)
        precondition(!game.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: true,
                                     macObservationOptIn: true, sourcesReady: true, countUpReady: true))
        precondition(!game.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false,
                                     macObservationOptIn: false, countUpReady: false))
        precondition(game.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false,
                                    macObservationOptIn: false, countUpReady: true))
        precondition(!measurement.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: true, macObservationOptIn: true))
        precondition(measurement.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false, macObservationOptIn: false))
        precondition(!probe.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false, macObservationOptIn: true, sourcesReady: true))
        precondition(!probe.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: true, macObservationOptIn: false, sourcesReady: true))
        precondition(!probe.mayStart(commonReady: false, boardReady: false, diagnosticsBuild: true, macObservationOptIn: true, sourcesReady: true))
        precondition(!probe.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: true, macObservationOptIn: true))
        precondition(probe.mayStart(commonReady: true, boardReady: false, diagnosticsBuild: true, macObservationOptIn: true, sourcesReady: true))
        precondition(!measurement.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false, macObservationOptIn: true))
        precondition(measurement.mayStart(commonReady: true, boardReady: true, diagnosticsBuild: false, macObservationOptIn: true, sourcesReady: true))
        let documents = URL(fileURLWithPath: "/synthetic/documents", isDirectory: true)
        let support = URL(fileURLWithPath: "/synthetic/support", isDirectory: true)
        precondition(probe.recordingRoot(documents: documents, applicationSupport: support) == support.appendingPathComponent("ProbeRecordings", isDirectory: true))
        precondition(measurement.recordingRoot(documents: documents, applicationSupport: support) == documents.appendingPathComponent("PoseTrack-Lab-3", isDirectory: true))
        precondition(probe.automaticStopSeconds == 4)
        precondition(measurement.automaticStopSeconds == nil)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: fixture) }
        let privateRoot = fixture.appendingPathComponent("private", isDirectory: true)
        try DiagnosticsProbeStorage.prepare(root: privateRoot)
        let rootValues = try privateRoot.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(rootValues.isExcludedFromBackup == true)
        let mode = try fm.attributesOfItem(atPath: privateRoot.path)[.posixPermissions] as! NSNumber
        precondition(mode.intValue & 0o077 == 0)
        let marker = fixture.appendingPathComponent("existing-synthetic-marker")
        try Data([1, 2, 3]).write(to: marker)
        let link = fixture.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: privateRoot)
        do { try DiagnosticsProbeStorage.prepare(root: link); preconditionFailure("accepted symlink") }
        catch {}
        let preserved = try Data(contentsOf: marker); precondition(preserved == Data([1, 2, 3]))
        let publicRoot = fixture.appendingPathComponent("public", isDirectory: true)
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        do { try DiagnosticsProbeStorage.prepare(root: publicRoot); preconditionFailure("accepted public root") }
        catch {}
        print("PASS: uncalibrated measurements blocked; diagnostic build and opt-in required; connected-camera gate retained; source opt-ins confirmed; private probe path/permissions/backup exclusion; rejected unsafe roots; auto-stop fixed at 4 seconds")
    }
}
