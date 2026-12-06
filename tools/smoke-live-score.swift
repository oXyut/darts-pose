import Foundation
import ImageIO
@main struct TestScore {
 static func main() throws {
    var seq=ScoreTransitions()
    precondition(seq.accept(0,at:0)==nil && seq.accept(0,at:0.2)==nil)
    precondition(seq.accept(0,at:0.4)?.displayedTotal==0)
    precondition(seq.accept(8,at:0.6)==nil && seq.accept(nil,at:0.8)==nil)
    precondition(seq.accept(8,at:1.0)==nil && seq.accept(8,at:1.2)==nil)
    precondition(seq.accept(8,at:1.4)?.delta==8)
    precondition(seq.accept(80,at:1.6)==nil && seq.accept(80,at:1.8)==nil)
    let jump=seq.accept(80,at:2)
    precondition(jump != nil && jump?.delta==nil)
    precondition(seq.accept(0,at:2.2)==nil && seq.accept(0,at:2.4)==nil)
    let reset=seq.accept(0,at:2.6)
    precondition(reset != nil && reset?.delta==nil)
    print("stability, missing samples, large jumps and reset passed");fflush(stdout)
    let reader=ScoreReader()
    var detector=ScoreTransitions()
    var durations=[Double]()
    var args=Array(CommandLine.arguments.dropFirst())
    var fps=5.0
    if args.first=="--fps",args.count>=2,let rate=Double(args[1]),rate.isFinite,rate>0 {
        fps=rate
        args.removeFirst(2)
    }
    for (index,path) in args.enumerated() {
        guard let source=CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),
              let im=CGImageSourceCreateImageAtIndex(source,0,nil) else { continue }
        let start=ProcessInfo.processInfo.systemUptime
        let value=reader.read(im)
        let duration=(ProcessInfo.processInfo.systemUptime-start)*1000
        durations.append(duration)
        if let e=detector.accept(value,at:Double(index)/fps) { print("t=\(e.observedAt) total=\(e.displayedTotal) delta=\(String(describing:e.delta))");fflush(stdout) }
    }
    if !durations.isEmpty {
        let time=durations.sorted()
        print("samples=\(time.count) median_ms=\(time[time.count/2]) p95_ms=\(time[Int(Double(time.count-1)*0.95)])")
    }
 }
}
