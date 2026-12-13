import Foundation

@main enum TraceStreamSmoke {
    static func main() {
        let fixture = Data(repeating: 0x42, count: 48_123)
        func read(_ input: Data, advertised: Int, deadline: Double = LabClock.now + 2, cancelled: Bool = false) -> Data? {
            LabPeer.readTraceStream(InputStream(data: input), count: advertised, deadline: deadline, cancelled: { cancelled })
        }
        precondition(read(fixture, advertised: fixture.count) == fixture)
        precondition(read(fixture, advertised: fixture.count - 1) == nil)
        precondition(read(fixture, advertised: fixture.count + 1) == nil)
        precondition(read(fixture, advertised: 4 * 1024 * 1024 + 1) == nil)
        precondition(read(fixture, advertised: fixture.count, cancelled: true) == nil)
        precondition(read(fixture, advertised: fixture.count, deadline: LabClock.now - 1) == nil)
        print("PASS: bounded read, exactly declared bytes, EOF, overflow, cancellation and expiry")
    }
}
