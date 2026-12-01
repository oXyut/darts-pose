import Foundation

@main struct LabClockSmoke {
    static func main() throws {
        let N = LabClock.estimate(100, 205.009, 205.011, 100.020)!
        precondition(abs(N.offset - 105) < 0.000001)
        precondition(abs(N.rtt - 0.018) < 0.000001)
        precondition(LabClock.estimate(100, 200, 202, 101) == nil)
        precondition(LabClock.estimate(100, 200, 200, 100.3) == nil)
        precondition(LabClock.estimate(100, .nan, 200, 100.02) == nil)
        precondition(LabClock.estimate(100, 201, 200, 100.02) == nil)
        let run = UUID(), packet = LabMessage(kind:"start",id:run,a:205.1)
        let restored = try JSONDecoder().decode(LabMessage.self,from:JSONEncoder().encode(packet))
        precondition(restored.kind == "start" && restored.id == run && restored.a == 205.1)
        print("Clock estimation, invalid timing and message round-trip passed; no camera or networking exercised")
    }
}
