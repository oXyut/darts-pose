import Foundation

struct BoardPoint: Codable, Equatable {
    let x: Double
    let y: Double
    var radius: Double { hypot(x,y) }
    var finite: Bool { x.isFinite && y.isFinite }
    func distance(_ other: Self) -> Double { hypot(x-other.x,y-other.y) }
}

enum BoardError: LocalizedError {
    case calibration(String), invalidThrow
    var errorDescription: String? {
        switch self {
        case .calibration(let reason): return reason
        case .invalidThrow: return "ラウンド・投順・点数または計測点を確認してください。"
        }
    }
}

struct BoardHomography: Codable {
    let h: [Double]
    static let anchors = [BoardPoint(x:0,y:-1), .init(x:1,y:0), .init(x:0,y:1), .init(x:-1,y:0)]

    init(_ from: [BoardPoint]) throws {
        guard from.count == 4, from.allSatisfy({ $0.finite && (0...1).contains($0.x) && (0...1).contains($0.y) })
        else { throw BoardError.calibration("外周の基準点を4つ選んでください。") }
        let turns = (0..<4).map { i in
            let a = from[i], b = from[(i+1)%4], c = from[(i+2)%4]
            return (b.x-a.x)*(c.y-b.y)-(b.y-a.y)*(c.x-b.x)
        }
        guard turns.allSatisfy({ $0 > 0.000_05 })
        else { throw BoardError.calibration("基準点が近すぎるか順番が違います。上→右→下→左の順で選んでください。") }
        var m: [[Double]] = []
        for (a,b) in zip(from, Self.anchors) {
            m.append([a.x,a.y,1,0,0,0,-a.x*b.x,-a.y*b.x,b.x])
            m.append([0,0,0,a.x,a.y,1,-a.x*b.y,-a.y*b.y,b.y])
        }
        for col in 0..<8 {
            guard let pivot = (col..<8).max(by:{ abs(m[$0][col]) < abs(m[$1][col]) }),
                  abs(m[pivot][col]) > 1e-9 else { throw BoardError.calibration("盤面の補正が求まりません。") }
            m.swapAt(col,pivot)
            let d = m[col][col]
            for k in col..<9 { m[col][k] /= d }
            for row in 0..<8 where row != col {
                let factor = m[row][col]
                for k in col..<9 { m[row][k] -= factor*m[col][k] }
            }
        }
        h = m.map { $0[8] } + [1]
        let denominators = from.map { h[6]*$0.x+h[7]*$0.y+1 }
        guard denominators.allSatisfy({ $0 > 1e-4 }) || denominators.allSatisfy({ $0 < -1e-4 })
        else { throw BoardError.calibration("盤面補正が不安定です。") }
    }

    func sourcePoint(_ p: BoardPoint) -> BoardPoint? {
        guard h.count == 9,p.finite else { return nil }
        let a=h[0], b=h[1], c=h[2], d=h[3], e=h[4], f=h[5], g=h[6], j=h[7], k=h[8]
        let x=p.x, y=p.y
        let w=(d*j-e*g)*x+(b*g-a*j)*y+a*e-b*d
        guard abs(w)>1e-7 else { return nil }
        let q=BoardPoint(x:((e*k-f*j)*x+(c*j-b*k)*y+b*f-c*e)/w,
                         y:((f*g-d*k)*x+(a*k-c*g)*y+c*d-a*f)/w)
        return q.finite ? q : nil
    }

    func transform(_ p: BoardPoint) -> BoardPoint? {
        guard h.count == 9, p.finite else { return nil }
        let d = h[6]*p.x+h[7]*p.y+h[8]
        guard d.isFinite, abs(d)>1e-7 else { return nil }
        let q = BoardPoint(x:(h[0]*p.x+h[1]*p.y+h[2])/d,y:(h[3]*p.x+h[4]*p.y+h[5])/d)
        return q.finite ? q : nil
    }
}

struct BoardCalibration: Codable {
    let map: BoardHomography
    let landmarks: [BoardPoint]
    let diameterMM: Double
    let centerResidualMM: Double
    let ringRadii: [Double]   // inner bull, outer bull, triple inner, triple outer, double inner
    static let labels = [
        "① 上：ダブル20の外周（区画の真ん中）", "② 右：ダブル6の外周（区画の真ん中）",
        "③ 下：ダブル3の外周（区画の真ん中）", "④ 左：ダブル11の外周（区画の真ん中）",
        "⑤ ブルの中心", "⑥ 6方向：インブルの外側", "⑦ 6方向：アウターブルの外側",
        "⑧ 6方向：トリプルの内側", "⑨ 6方向：トリプルの外側", "⑩ 6方向：ダブルの内側"
    ]
    init(points: [BoardPoint], diameterMM: Double) throws {
        guard points.count==Self.labels.count, diameterMM.isFinite, (100...1000).contains(diameterMM),
              points.allSatisfy({ $0.finite && (0...1).contains($0.x) && (0...1).contains($0.y) }) else {
            throw BoardError.calibration("基準10点と実寸の直径（mm）を確認してください。")
        }
        let map = try BoardHomography(Array(points.prefix(4)))
        guard let center = map.transform(points[4]), center.radius <= 0.035 else {
            throw BoardError.calibration("補正後の中心がブルとずれています。外周4点を選び直してください。")
        }
        let rings = points.suffix(5).compactMap { map.transform($0) }
        let radii = rings.map(\.radius)
        guard radii.count==5, rings.allSatisfy({ $0.x>0 && abs($0.y)<0.035 }),
              radii[0]>0.005, radii[4]<0.995,
              zip(radii,radii.dropFirst()).allSatisfy({ $1-$0>0.006 }) else {
            throw BoardError.calibration("リング境界はブルから右（6）への直線上で、内側から順に選んでください。")
        }
        self.map=map; self.landmarks=points; self.diameterMM=diameterMM; self.ringRadii=radii
        self.centerResidualMM=center.radius*diameterMM/2
    }

    static let sectors = [20,1,18,4,13,6,10,15,2,17,3,19,7,16,8,11,14,9,12,5]
    func measure(_ pixel: BoardPoint) throws -> BoardLanding {
        guard ringRadii.count==5, let q=map.transform(pixel), q.radius<=5 else { throw BoardError.invalidThrow }
        let r=q.radius, mm=diameterMM/2
        var angle=atan2(q.x,-q.y)
        if angle < 0 { angle += 2 * .pi }
        let turn=angle/(.pi/10)
        let sector=Self.sectors[Int((turn+0.5).rounded(.down))%20]
        let band: String, nominal: Int
        if r < ringRadii[0] { band="DB"; nominal=50 }
        else if r < ringRadii[1] { band="SB"; nominal=50 }
        else if r>1 { band="OFF"; nominal=0 }
        else if r>=ringRadii[4] { band="D\(sector)"; nominal=2*sector }
        else if r>=ringRadii[2] && r<ringRadii[3] { band="T\(sector)"; nominal=3*sector }
        else { band="S\(sector)"; nominal=sector }
        let tolerance=2.0/mm
        // Count-Up's two bull rings have the same points. Their shared edge doesn't invalidate points.
        let nearRing=Array(ringRadii.dropFirst()).contains { abs(r-$0)<tolerance } || abs(r-1)<tolerance
        let nearSector=r>=ringRadii[1] && r<=1 && r*abs(sin((turn+0.5-(turn+0.5).rounded()) * .pi/10))<tolerance
        return BoardLanding(locationMM:.init(x:q.x*mm,y:-q.y*mm),distanceMM:r*mm,
                            sector:band, estimatedPoints:(nearRing || nearSector) ? nil : nominal,
                            nearBoundary:nearRing || nearSector)
    }

    enum TripleBandSide: String {
        case inside="トリプル帯より内側"
        case triple="トリプル帯"
        case outside="トリプル帯より外側"
    }

    func tripleBandDistance(_ side:TripleBandSide)->ClosedRange<Double>? {
        guard ringRadii.count==5 else { return nil }
        let radius=diameterMM/2,inner=ringRadii[2]*radius,outer=ringRadii[3]*radius
        switch side {
        case .inside:return 0...inner
        case .triple:return inner...outer
        case .outside:return outer...radius
        }
    }

    /// A coarse estimate can survive uncertainty within one zone. Never classify
    /// as inside/outside when endpoints disagree or brush a ring wire.
    func tripleBandSide(for points:[BoardPoint],marginMM:Double=5)->TripleBandSide? {
        guard points.count>=2,ringRadii.count==5,marginMM>=0 else { return nil }
        let margin=2*marginMM/diameterMM, inner=ringRadii[2],outer=ringRadii[3]
        let sides=points.compactMap { p -> TripleBandSide? in
            guard let r=map.transform(p)?.radius,r<=1 else { return nil }
            if r<inner-margin { return .inside }
            if r>outer+margin { return .outside }
            if r>inner+margin && r<outer-margin { return .triple }
            return nil
        }
        guard sides.count==points.count,let result=sides.first,sides.allSatisfy({$0==result}) else { return nil }
        return result
    }

    /// The electronic board is authoritative. A camera candidate near a wire
    /// may match either side; a conflicting unambiguous candidate must not be recorded.
    func canMatchObservedScore(_ score:Int,at point:BoardPoint)->Bool {
        guard let landing=try? measure(point) else { return false }
        if let estimate=landing.estimatedPoints { return estimate==score }
        guard let center=map.transform(point) else { return false }
        func nominal(_ label:String)->Int? {
            if label=="SB" || label=="DB" { return 50 }
            if label=="OFF" { return 0 }
            guard let value=Int(label.dropFirst()) else { return nil }
            return value*(label.first=="T" ? 3 : label.first=="D" ? 2 : 1)
        }
        if nominal(landing.sector)==score { return true }
        for mm in [1.5,3.0] {
            for sector in 0..<24 {
                let angle=Double(sector)*(.pi/12), r=2*mm/diameterMM
                let q=BoardPoint(x:center.x+r*cos(angle),y:center.y+r*sin(angle))
                if let p=map.sourcePoint(q),let nearby=try? measure(p),nominal(nearby.sector)==score { return true }
            }
        }
        return false
    }

}

struct BoardSetupSnapshot: Codable {
    let calibration: BoardCalibration
    let frameWidth: Int
    let frameHeight: Int

    init?(calibration:BoardCalibration, frameWidth:Int, frameHeight:Int) {
        guard frameWidth>0,frameHeight>0 else { return nil }
        self.calibration=calibration
        self.frameWidth=frameWidth
        self.frameHeight=frameHeight
    }
    func matchesFrame(width:Int,height:Int) -> Bool {
        frameWidth == width && frameHeight == height
    }
}

struct BoardLanding: Codable {
    let locationMM: BoardPoint
    let distanceMM: Double
    let sector: String
    let estimatedPoints: Int?
    let nearBoundary: Bool
}

struct BoardPoseJoint: Codable {
    let i: Int
    let x, y, z: Double
    let visibility, presence: Double?
}
struct BoardPoseFrame: Codable {
    let t_ms: Int
    let joints: [BoardPoseJoint]
}
struct BoardPoseLink: Codable {
    let device: String
    let estimatedMacTimeS: Double
    let millisecondsBeforeImpact: Double
    let frame: BoardPoseFrame
}
struct BoardLiveSample {
    let macS:Double
    let joints:[BoardPoseJoint]
}

enum BoardLiveFeedback {
    static func text(_ links:[BoardPoseLink]) -> String {
        guard !links.isEmpty else { return "姿勢データがまだ揃っていません。端末の接続と画角を確認してください。" }
        let wrists=links.compactMap { l in l.frame.joints.first { $0.i==16 } }
        let visible=wrists.filter { ($0.visibility ?? 0)>=0.5 && ($0.presence ?? 0)>=0.5 &&
            (0...1).contains($0.x) && (0...1).contains($0.y) }
        if visible.count<2 { return "投球直前の右手首を追えていません。腕が隠れない角度を試してください。" }
        if visible.contains(where: { $0.x<0.08 || $0.x>0.92 || $0.y<0.08 || $0.y>0.92 }) {
            return "右手首が画面端に近いです。投げる方向に余白を足すと比較しやすくなります。"
        }
        return "右手首を追えています。フォームの良し悪しはこの計測だけでは判定しません。"
    }
}

enum BoardPoseSummary {
    private static func visible(_ joints:[BoardPoseJoint],_ id:Int)->BoardPoseJoint? {
        joints.first { j in
            j.i==id && (j.visibility ?? 0)>=0.5 && (j.presence ?? 0)>=0.5 &&
            (0.03...0.97).contains(j.x) && (0.03...0.97).contains(j.y)
        }
    }
    static func rightArmVisibleCount(_ links:[BoardPoseLink])->Int {
        links.count { link in [12,14,16].allSatisfy { visible(link.frame.joints,$0) != nil } }
    }

    /// Vertical motion in the image relative to the shoulder, not a 3D angle
    /// or a verdict on technique. Withhold when the arm leaves the view or
    /// the timing around the optical cue is sparsely sampled.
    static func rightElbowVerticalTravel(_ links:[BoardPoseLink])->Double? {
        let relevant=links.filter { (0...550).contains($0.millisecondsBeforeImpact) }
            .sorted { $0.estimatedMacTimeS<$1.estimatedMacTimeS }
        guard relevant.count>=3,let first=relevant.first,let last=relevant.last,
              last.estimatedMacTimeS-first.estimatedMacTimeS>=0.24,
              first.millisecondsBeforeImpact>=300,last.millisecondsBeforeImpact<=160,
              zip(relevant,relevant.dropFirst()).allSatisfy({
                  (0.001...0.26).contains($1.estimatedMacTimeS-$0.estimatedMacTimeS)
              }) else { return nil }
        let values=relevant.compactMap { link -> Double? in
            let joints=link.frame.joints
            guard let shoulder=visible(joints,12),let elbow=visible(joints,14),visible(joints,16) != nil else { return nil }
            return elbow.y-shoulder.y
        }
        guard values.count==relevant.count,let min=values.min(),let max=values.max() else { return nil }
        return (max-min)*100
    }
}

struct BoardPoseSequence {
    let device: String
    let videoZeroOnMacS: Double
    let frames: [BoardPoseFrame]

    func preceding(_ impactS: Double, windowS: Double = 0.45) -> [BoardPoseLink] {
        guard impactS.isFinite, videoZeroOnMacS.isFinite, windowS > 0, windowS <= 1 else { return [] }
        // From synchronized video time only. This is the lead-up to impact, not exact release.
        let a=(impactS-windowS-videoZeroOnMacS)*1000, b=(impactS-videoZeroOnMacS)*1000
        guard let last=frames.last?.t_ms, b>=0, b-Double(last)<=150 else { return [] }
        return frames.filter { f in
            Double(f.t_ms)>=a && Double(f.t_ms)<=b && !f.joints.isEmpty
        }.map { f in
            let t=videoZeroOnMacS+Double(f.t_ms)/1000
            return BoardPoseLink(device:device,estimatedMacTimeS:t,millisecondsBeforeImpact:(impactS-t)*1000,frame:f)
        }
    }
}

struct BoardThrow: Codable, Identifiable {
    enum Kind: String, Codable { case hit, miss, unknown }
    let round: Int
    let slot: Int
    let kind: Kind
    let tipFrameS: Double?
    let impactS: Double?
    let imagePoint: BoardPoint?
    let landing: BoardLanding?
    let observedPoints: Int?
    /// Present for an observed DARTSLIVE total change, never used as an impact timestamp.
    let scoreObservedAtS: Double?
    /// First persistent visible flight; suitable for approximate pose alignment,
    /// not interchangeable with the optical contact time.
    let firstVisibleFlightS:Double?
    var poseAnchorS:Double? { impactS ?? firstVisibleFlightS }
    let poses: [BoardPoseLink]
    var id: String { "\(round)-\(slot)" }
    var estimatedPoints: Int? { kind == .miss ? 0 : landing?.estimatedPoints }

    init(round: Int, slot: Int, kind: Kind, tipFrameS: Double?, impactS: Double?, imagePoint: BoardPoint?,
         landing: BoardLanding?, observedPoints: Int?, poses: [BoardPoseLink], scoreObservedAtS:Double?=nil, firstVisibleFlightS:Double?=nil) throws {
        guard (1...8).contains(round), (1...3).contains(slot),
              observedPoints.map({ (0...60).contains($0) }) ?? true,
              scoreObservedAtS.map({ $0.isFinite && $0>=0 && observedPoints != nil }) ?? true,
              tipFrameS.map({ $0.isFinite && $0>=0 }) ?? true,
              impactS.map({ $0.isFinite && $0>=0 }) ?? true,
              firstVisibleFlightS.map({ $0.isFinite && $0>=0 }) ?? true,
              kind != .hit || (landing != nil && imagePoint != nil && tipFrameS != nil),
              kind == .hit || (landing == nil && imagePoint == nil)
        else { throw BoardError.invalidThrow }
        self.round=round; self.slot=slot; self.kind=kind; self.tipFrameS=tipFrameS; self.impactS=impactS
        self.imagePoint=imagePoint; self.landing=landing; self.observedPoints=observedPoints; self.scoreObservedAtS=scoreObservedAtS
        self.firstVisibleFlightS=firstVisibleFlightS;self.poses=poses
    }
}

/// Reviewable suggestion. Geometry never overwrites the observed score.
struct BoardImpactProposal: Identifiable {
    let id:UUID
    let imagePoint:BoardPoint
    let landing:BoardLanding
    let tipFrameS:Double
    let opticalImpactS:Double?
    var firstVisibleFlightS:Double?=nil
    var poseAnchorS:Double? { opticalImpactS ?? firstVisibleFlightS }
    let scoreObservedAtS:Double
    let observedPoints:Int

    func confirmed(round:Int,slot:Int,poses:[BoardPoseLink]) throws -> BoardThrow {
        try BoardThrow(round:round,slot:slot,kind:.hit,tipFrameS:tipFrameS,impactS:opticalImpactS,
                       imagePoint:imagePoint,landing:landing,observedPoints:observedPoints,
                       poses:poseAnchorS==nil ? [] : poses,scoreObservedAtS:scoreObservedAtS,
                       firstVisibleFlightS:firstVisibleFlightS)
    }
}

struct BoardRound: Codable {
    let round: Int
    let recordedThrows: Int
    let estimatedKnownSubtotal: Int
    let estimatedTotal: Int?
    let observedTotal: Int?
    let knownDistanceMeanMM: Double?
    static func summarize(_ items: [BoardThrow]) -> [Self] {
        Dictionary(grouping:items,by:\.round).keys.sorted().map { round in
            let t=items.filter { $0.round==round }
            let e=t.compactMap(\.estimatedPoints), actual=t.compactMap(\.observedPoints)
            let distances=t.compactMap { $0.landing?.distanceMM }
            let complete=Set(t.map(\.slot))==Set([1,2,3]) && t.count==3
            return Self(round:round,recordedThrows:t.count,estimatedKnownSubtotal:e.reduce(0,+),
                        estimatedTotal:complete && e.count==3 ? e.reduce(0,+) : nil,
                        observedTotal:complete && actual.count==3 ? actual.reduce(0,+) : nil,
                        knownDistanceMeanMM:distances.isEmpty ? nil : distances.reduce(0,+)/Double(distances.count))
        }
    }
}
