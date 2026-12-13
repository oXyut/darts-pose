import Foundation

@main enum ThreeRunSmoke {
    static func main() {
        let id = UUID(), stale = UUID(), all = Set(LabSlot.allCases)
        var run = ThreeRun(id:id,due:10)
        run.arm(.phone,id:id); run.arm(.tablet,id:stale)
        precondition(!run.commit(now:9,connected:all))
        run.confirm(.tablet,id:id)
        precondition(run.confirmed.isEmpty)
        run.arm(.tablet,id:id)
        precondition(!run.commit(now:9,connected:all))
        run.macPrepared = true
        precondition(!run.commit(now:9,connected:[.phone]))
        precondition(!run.commit(now:9.9,connected:all))
        precondition(run.commit(now:9,connected:all))
        precondition(!run.commit(now:9,connected:all))
        run.confirm(.phone,id:stale)
        precondition(run.confirmed.isEmpty)
        run.confirm(.phone,id:id)
        precondition(!run.fullyConfirmed)
        run.confirm(.tablet,id:id)
        precondition(run.fullyConfirmed)
        precondition(run.destination(for:"\(stale)-video.mov",from:.phone) == nil)
        precondition(run.destination(for:"\(id)-../video.mov",from:.phone) == nil)
        precondition(run.destination(for:"\(id)-ipad-video.mov",from:.phone) == nil)
        for slot in LabSlot.allCases {
            for file in LabSlot.media {
                let name = "\(id)-\(file)"
                let destination = slot.rawValue + "-" + file
                precondition(run.destination(for:name,from:slot) == destination)
                run.saved(destination,from:slot)
                precondition(run.destination(for:name,from:slot) == nil)
            }
        }
        precondition(!run.complete)
        run.macSaved = true
        precondition(run.complete && run.files.count == 6)
        print("ThreeRun: 2-peer gating, timing, stale and duplicate files, and completion passed")
    }
}
