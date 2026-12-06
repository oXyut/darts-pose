import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class BoardReviewModel: ObservableObject {
    @Published var frame: BoardVideoFrame?
    @Published var straight: CGImage?
    @Published var candidate: BoardPoint?
    @Published var candidateTime: Double?
    @Published var current: BoardPoint?
    @Published var range=0.0
    @Published var stride=1.0/30
    @Published var position=0.0
    @Published var points=[BoardPoint]()
    @Published var calibration: BoardCalibration?
    @Published var diameter=393.7
    @Published var round=1
    @Published var slot=1
    @Published var observed=""
    @Published var throwsLog=[BoardThrow]()
    @Published var impact: Double?
    @Published var status="盤面動画または、Macで準備した盤面カメラを選んでください。"
    @Published var live=false
    @Published var source="未選択"
    @Published var poseSources=0
    @Published var baselineReady=false
    @Published private(set) var autoSearching=false
    @Published private(set) var autoAgreement:Double?
    @Published var liveFeedback: String?
    private var gen: AVAssetImageGenerator?
    private var task: Task<Void,Never>?
    private var poses=[BoardPoseSequence]()
    private var reference:[UInt8]?
    private var lastCandidate:BoardPoint?
    private var candidateSince: Double?
    private var lastTipFrame: Double?
    var lastLandingPoint: BoardPoint? { throwsLog.last?.imagePoint }
    private var processing=false
    private var autoRequested=false
    private var autoAttempts=0
    private var autoNextFrameAfter = -Double.infinity
    private var revision=UUID()
    private let worker=DispatchQueue(label:"board.rectification",qos:.userInitiated)
    private let warp=BoardWarp()
    @Published private(set) var scoreRegion:ScoreRegion?
    @Published private(set) var scoreboardTotal:Int?
    @Published private(set) var scoreboardText="得点欄を設定すると、表示中の合計を読み取ります。"
    private let scoreQueue=DispatchQueue(label:"board.score.read",qos:.utility)
    private let scoreOCR=ScoreReader()
    private var scores=ScoreTransitions()
    private var scoreReading=false
    private var lastScoreSample = -Double.infinity
    private var scoreGeneration=UUID()
    private var scoreMisses=0
    private var lastGoodScoreAt:Double?
    @Published private(set) var scoreReadable=false
    var hasImpactReference:Bool { impactClear != nil && impactSetup != nil }
    var impactStartIssue:String? {
        if !live { return "盤面カメラのライブ映像を開いてください。" }
        if !hasImpactReference { return "矢のない盤面で補正を確定してください。" }
        if scoreRegion==nil { return "得点枠を設定してください。緑の枠は［適用］で確定します。" }
        if !scoreReadable { return "得点が安定して読めるまで録画は始まりません。" }
        if !impactProposals.isEmpty { return "前回の着弾候補を記録するか、見送ってください。" }
        return nil
    }
    @Published private(set) var impactPreviewPoint:BoardPoint?
    @Published private(set) var impactPreviewText:String?
    @Published private(set) var impactTripleSide:BoardCalibration.TripleBandSide?
    @Published private(set) var measurementScore:Int?
    @Published private(set) var measurementPoseAnchor:Double?
    @Published private(set) var measurementDistanceMM:Double?
    var measurementDistanceRange:ClosedRange<Double>? {
        impactTripleSide.flatMap { calibration?.tripleBandDistance($0) }
    }
    private var impactClear:ImpactSlice?
    private var impactSetup:LiveImpactConfig?
    private var recentFrames=[BoardVideoFrame]()
    private var impactStream:LiveImpactConfig?
    private var impactFrames=[ImpactSlice]()
    private var impactPending:Double?
    private var lastStableScoreAt:Double?
    private var impactJob=UUID()
    private var impactComputing=false
    private var waitingForTiming=false
    private let impactWorker=DispatchQueue(label:"board.impact.detect",qos:.utility)

    @Published private(set) var visionBusy=false
    @Published private(set) var visionHint:String?
    @Published private(set) var hasVisionImpact=false
    @Published private(set) var jevImpactImages:[CGImage]=[]
    @Published private(set) var jevScoreSearch:CGRect?
    @Published private(set) var jevScoreCandidate:ScoreRegion?
    private var jevScoreImage:BoardVideoFrame?
    private var jevScoreFrames=[BoardVideoFrame]()
    var reviewImage:BoardVideoFrame? { jevScoreImage ?? frame }
    private var jevScoreJob=UUID()
    private var visionImpact:(before:ImpactSlice,after:ImpactSlice,config:LiveImpactConfig,points:[BoardPoint],
                              ticket:ImpactReviewLifetime.Ticket,total:Int,time:Double,history:[ImpactSlice],clear:ImpactSlice,flight:CGRect?,delta:Int?,motion:Double?,firstVisible:Double?)?
    struct VisionResult:Identifiable {
        let id:UUID
        let text:String
    }
    @Published private(set) var visionResults:[VisionResult]=[]
    private var visionLifetime=ImpactReviewLifetime()
    private var impactTotal:Int?
    private var impactDelta:Int?
    @Published private(set) var impactProposals:[BoardImpactProposal]=[]
    var currentImpactHasVisionResult:Bool {
        visionResults.contains { $0.id==visionLifetime.current?.event }
    }
    private func resetImpactReview() {
        visionLifetime.invalidate();visionResults=[]
        visionImpact=nil;hasVisionImpact=false;impactTotal=nil;impactDelta=nil;jevImpactImages=[]
        impactProposals=[];impactTripleSide=nil;measurementScore=nil;measurementPoseAnchor=nil;measurementDistanceMM=nil
    }
    private static var visionRequests=0
    var hasVisionKey:Bool { DartVisionReview.configured }
    var hasJevKey:Bool { JevBox.configured }
    var canReviewImpact:Bool { hasJevKey || (hasVisionKey && visionImpact?.points.isEmpty==false) }

    private func beginVision(jev:Bool=false) -> Bool {
        guard (jev ? hasJevKey : hasVisionKey),!visionBusy,Self.visionRequests<100 else { return false }
        Self.visionRequests+=1;visionBusy=true;visionHint="AIが候補を比較中…"
        return true
    }

    func refineScoreWithVision() {
        guard live,let region=scoreRegion,let frame,
              let crop=region.crop(frame.image),
              let evidence=DartVisionReview.scoreContactSheet([crop]),beginVision() else { return }
        let ticket=scoreGeneration
        let localBefore=scoreboardTotal
        let options=[
            DartVisionReview.Choice(id:"complete",description:"The image to the right of the A label shows one complete, readable number, with no missing or cut-off digit and no unrelated nearby text."),
            DartVisionReview.Choice(id:"inadequate",description:"A digit appears cut off, the number is not clearly readable, or unrelated UI text is included.")
        ]
        let recent=Array(recentFrames.suffix(5)),ocr=scoreOCR
        Task {
            let verdict=await DartVisionReview.choose(options,images:[evidence],instructions:
                "Check a crop of a scoreboard. Ignore the A label in the left gutter. Determine whether the crop to its right contains a complete readable number with all digits visible. Do not provide a score or compare it with any other crop. Choose none only if the evidence is ambiguous.")
            let totals:[Int]
            if verdict.candidate=="complete" {
                totals=await Task.detached(priority:.utility) {
                    recent.compactMap { region.crop($0.image).flatMap { ocr.read($0) } }
                }.value
            } else { totals=[] }
            visionBusy=false
            guard ticket==scoreGeneration,live else { visionHint=nil;return }
            if verdict.candidate=="complete" {
                if totals.count>=3,Set(totals).count==1,let current=scoreboardTotal,
                   current==totals.first,(localBefore==nil || localBefore==current) {
                    visionHint="AIとMacが現在の得点枠を確認：\(current)点。枠はそのまま。"
                } else {
                    visionHint="AIは枠を確認しましたが、Macの得点読取が安定せず保留。枠はそのまま。"
                }
            } else if verdict.candidate=="inadequate" {
                visionHint="AIは得点の一部が欠けているか、周囲の表示が混ざっていると判定。枠はそのまま。"
            } else { visionHint=verdict.status+" 元の枠を維持。" }
        }
    }

    func prepareJevScoreSearch() {
        guard live,let frame,let calibration,!visionBusy else { return }
        discardJevScore()
        let area:CGRect
        if let region=scoreRegion {
            area=region.rect.insetBy(dx:-0.065,dy:-0.065)
        } else {
            let marks=calibration.landmarks.prefix(4)
            guard let left=marks.map({$0.x}).min(),let right=marks.map({$0.x}).max(),
                  let bottom=marks.map({$0.y}).max() else { return }
            let top=min(0.89,bottom+0.055)
            let width=max(0.19,min(0.44,(right-left)*1.48))
            area=CGRect(x:(left+right-width)/2,y:top,width:width,height:1-top)
        }
        let unit=area.intersection(CGRect(x:0,y:0,width:1,height:1))
        guard !unit.isNull,unit.width>0.03,unit.height>0.03 else { return }
        jevScoreSearch=unit;jevScoreImage=frame;jevScoreFrames=recentFrames
        visionHint="青い枠がTypeSafeへ送る範囲です。得点欄が内側にあり、人などが写っていないことを確認してください。"
    }

    func discardJevScore() {
        jevScoreSearch=nil;jevScoreCandidate=nil;jevScoreImage=nil;jevScoreFrames.removeAll();jevScoreJob=UUID()
    }

    func searchJevScore() {
        guard let area=jevScoreSearch,let frozen=jevScoreImage,live else { return }
        let w=frozen.image.width,h=frozen.image.height
        let crop=CGRect(x:area.minX*CGFloat(w),y:area.minY*CGFloat(h),width:area.width*CGFloat(w),height:area.height*CGFloat(h))
            .integral.intersection(CGRect(x:0,y:0,width:w,height:h))
        guard let image=frozen.image.cropping(to:crop),beginVision(jev:true) else { return }
        let generation=scoreGeneration,job=jevScoreJob,ocr=scoreOCR,previous=scoreReadable ? scoreboardTotal : nil
        let samples=jevScoreFrames.filter { $0.image.width==w && $0.image.height==h }
        Task {
            let answer=await JevBox.find([image],instruction:"Box the large bright total-score digits near the center of the small tablet display in state.current. Only the large digits, not the tablet or the smaller numbers.",minimumConfidence:0.45)
            visionBusy=false
            guard live,generation==scoreGeneration,job==jevScoreJob else { return }
            jevScoreSearch=nil;jevScoreImage=nil;jevScoreFrames.removeAll()
            switch answer {
            case .failed(let reason):visionHint=reason+" 元の得点枠は変更していません。"
            case .box(let r):
                guard let region=JevBox.scoreRegion(box:r,crop:crop,width:w,height:h) else {
                    visionHint="Jevの得点枠が広すぎるか狭すぎるため保留。";return
                }
                let agreed=await Task.detached(priority:.utility) { () -> (ScoreRegion,Int)? in
                    let limit=CGRect(x:crop.minX/CGFloat(w),y:crop.minY/CGFloat(h),
                                     width:crop.width/CGFloat(w),height:crop.height/CGFloat(h))
                    let roi=region.rect
                    let sizeOptions:[(CGFloat,CGFloat)]=[(0,0),(0.08,0.12),(0.16,0.23),(0,-0.08)]
                    let offsets:[(CGFloat,CGFloat)]=[(0,0),(0,-0.13),(0,0.13),(-0.11,0),(0.11,0)]
                    var good=[(ScoreRegion,Int)]()
                    for (dx,dy) in offsets {
                        for (sx,sy) in sizeOptions {
                            let adjusted=roi.insetBy(dx:-roi.width*sx,dy:-roi.height*sy)
                                .offsetBy(dx:roi.width*dx,dy:roi.height*dy).intersection(limit)
                            guard let candidate=ScoreRegion(adjusted),
                                  let value=candidate.crop(frozen.image).flatMap({ocr.read($0)}),
                                  previous==nil || previous==value else { continue }
                            let reads=samples.compactMap { candidate.crop($0.image).flatMap({ocr.read($0)}) }
                            if reads.count>=3,reads.allSatisfy({$0==value}) { good.append((candidate,value)) }
                        }
                    }
                    return Set(good.map{$0.1}).count==1 ? good.first : nil
                }.value
                guard live,generation==scoreGeneration,job==jevScoreJob else { return }
                jevScoreCandidate=agreed?.0
                if let (_,value)=agreed {
                    visionHint="緑の枠が候補です。Macで\(value)点を複数フレーム確認。合っていれば適用してください。"
                } else {
                    visionHint="Jevの候補から得点を安定して読めなかったため保留。元の枠は変更していません。"
                }
            }
        }
    }

    func applyJevScore() {
        guard let region=jevScoreCandidate else { return }
        setScoreRegion(region)
        visionHint="得点枠を適用しました。点数はDARTSLIVEの表示をMacで読み取ります。"
    }

    func prepareImpactWithJev() {
        guard live,let evidence=visionImpact,!visionBusy,
              let crop=JevBox.BoardCrop(width:evidence.config.w,height:evidence.config.h,flight:evidence.flight),
              let before=DartVisionReview.boardImage(evidence.before,cfg:evidence.config)?.cropping(to:crop.pixels),
              let after=DartVisionReview.boardImage(evidence.after,cfg:evidence.config)?.cropping(to:crop.pixels) else { return }
        jevImpactImages=[before,after]
    }

    func cancelImpactPreview() { jevImpactImages=[] }

    func reviewImpactWithJev() {
        guard live,let snapshot=calibration,let evidence=visionImpact,jevImpactImages.count==2,
              let crop=JevBox.BoardCrop(width:evidence.config.w,height:evidence.config.h,flight:evidence.flight),
              beginVision(jev:true) else { return }
        let images=jevImpactImages
        visionImpact=nil;hasVisionImpact=false;jevImpactImages=[]
        Task {
            let answer=await JevBox.find(images,instruction:"Box the new dart in state.current that has a yellow-green flight. Compare with state.before. Include the flight and shaft to the board-facing tip; exclude board markings and shadows.",
                                       minimumConfidence:evidence.flight==nil ? 0.75 : 0.55)
            let point:BoardPoint?,note:String
            switch answer {
            case .failed(let reason):point=nil;note=reason+" 着弾は保留。"
            case .box(let box):
                point=await Task.detached(priority:.utility) {
                    let boardBox=crop.boardBox(box)
                    guard boardBox.width*boardBox.height<=0.22,
                          evidence.flight.map({crop.containsFlight($0,in:boardBox)}) ?? true else { return nil as BoardPoint? }
                    return LiveImpactEstimator.tipEvidence(evidence.history,clear:evidence.clear,scoreAt:evidence.time,
                                                           config:evidence.config,searchBox:boardBox).stable
                }.value
                note="Jevの枠内で新しい先端を確かめられず、着弾は保留。"
            }
            visionBusy=false;visionHint=nil
            let disposition=visionLifetime.disposition(evidence.ticket)
            guard live,disposition != .expired else { return }
            let message:String
            if let point,let landing=try? snapshot.measure(point),
               let observed=evidence.delta,snapshot.canMatchObservedScore(observed,at:point) {
                if disposition == .current { impactPreviewPoint=point;measurementDistanceMM=landing.distanceMM }
                if let delta=evidence.delta,impactProposals.count<24,
                   !impactProposals.contains(where:{$0.id==evidence.ticket.event}) {
                    impactProposals.append(.init(id:evidence.ticket.event,imagePoint:point,landing:landing,
                        tipFrameS:evidence.after.t,opticalImpactS:evidence.motion,firstVisibleFlightS:evidence.firstVisible,
                        scoreObservedAtS:evidence.time,observedPoints:delta))
                    impactProposals.sort { $0.scoreObservedAtS < $1.scoreObservedAtS }
                }
                message=String(format:"Jev補助候補：ブルから約 %.0f mm（未確認）",landing.distanceMM)
            } else if point != nil { message="DARTSLIVEの得点と位置が一致せず保留。" }
            else { message=note }
            visionResults.append(.init(id:evidence.ticket.event,text:"合計 \(evidence.total) 点の投球 · "+message))
            if visionResults.count>4 { visionResults.removeFirst(visionResults.count-4) }
        }
    }
    func reviewImpactWithVision() {
        if hasJevKey { prepareImpactWithJev();return }
        guard live,let snapshot=calibration,let evidence=visionImpact,let before=DartVisionReview.boardImage(evidence.before,cfg:evidence.config),
              let after=DartVisionReview.boardImage(evidence.after,cfg:evidence.config,points:evidence.points),
              beginVision() else { return }
        visionImpact=nil;hasVisionImpact=false  // At most once for the same event.
        let options=evidence.points.indices.map { DartVisionReview.Choice(id:"tip_"+String($0),
            description:"Board point labelled "+String(UnicodeScalar(65+$0)!)) }
        Task {
            let verdict=await DartVisionReview.choose(options,images:[before,after],instructions:
                "Find the NEW dart board contact point in the after image. Choose only a supplied marker on the visible point. Ignore the flight, shaft, previous darts and shadows. Choose none if uncertain.")
            visionBusy=false
            visionHint=nil
            let disposition=visionLifetime.disposition(evidence.ticket)
            guard live,disposition != .expired else { return }
            let message:String
            if let index=options.firstIndex(where:{$0.id==verdict.candidate}),
               let observed=evidence.delta,snapshot.canMatchObservedScore(observed,at:evidence.points[index]),
               let landing=try? snapshot.measure(evidence.points[index]) {
                if disposition == .current { impactPreviewPoint=evidence.points[index] }
                message=String(format:"AI補助候補：ブルから約 %.0f mm（未確認）",landing.distanceMM)
            } else if verdict.candidate != nil { message="DARTSLIVEの得点と位置が一致せず保留。" }
            else { message=verdict.status+" 着弾は保留。" }
            visionResults.append(.init(id:evidence.ticket.event,text:"合計 \(evidence.total) 点の投球 · "+message))
            if visionResults.count>4 { visionResults.removeFirst(visionResults.count-4) }
        }
    }

    func armImpactPreview() -> LiveImpactConfig? {
        resetImpactReview();visionHint=nil
        impactPending=nil
        lastStableScoreAt=scoreReadable ? lastGoodScoreAt : nil
        waitingForTiming=lastStableScoreAt != nil
        impactFrames.removeAll()
        impactPreviewPoint=nil
        impactPreviewText=nil
        impactJob=UUID()
        impactStream=nil
        guard live,impactClear != nil,let cfg=impactSetup else {
            impactPreviewText="着弾保留：空の盤面の基準を取得できませんでした。";return nil
        }
        impactPreviewText=waitingForTiming ? "着弾待機：盤面の比較用映像を準備中。" : "着弾待機：得点欄の初期値を確認中。"
        impactStream=cfg
        return cfg
    }

    func stopImpactPreview() {
        impactStream=nil
        waitingForTiming=false
        impactFrames.removeAll()
        if impactPending != nil { impactPreviewText="着弾保留：停止までに投球後のフレームが揃いませんでした。" }
        impactPending=nil
        // Already-dispatched work has its own immutable frame snapshot; don't discard it
        // solely because capture stopped. A new run or calibration still expires it.
    }

    private func scoreImpact(_ event:ScoreTransitions.Event) {
        guard impactStream != nil else { return }
        let previousRead=lastStableScoreAt
        lastStableScoreAt=event.observedAt
        guard let previousRead else {
            waitingForTiming=true
            impactPreviewText="着弾待機：盤面の比較用映像を準備中。"
            return // Initial total is not a throw.
        }
        waitingForTiming=false
        visionImpact=nil;hasVisionImpact=false;jevImpactImages=[]
        _ = visionLifetime.startEvent()
        impactTotal=event.displayedTotal
        impactDelta=event.delta
        measurementScore=event.delta;measurementPoseAnchor=nil;measurementDistanceMM=nil
        impactPreviewPoint=nil;impactTripleSide=nil
        impactPending=nil
        impactJob=UUID()
        guard event.delta != nil else { impactPreviewText="着弾待機：投球に対応しない得点更新。"; return }
        guard event.observedAt-previousRead>=2*LiveImpactEstimator.tolerance else {
            impactPreviewText="更新が近すぎるため、着弾候補を保留。"
            return
        }
        impactPending=event.observedAt
        impactPreviewText="盤面映像から候補を確認中…"
    }

    func addImpactSample(_ sample:ImpactSlice) {
        guard let cfg=impactStream,live,let clear=impactClear,clear.pixels.count==sample.pixels.count else { return }
        guard impactFrames.last.map({$0.t<sample.t}) ?? true else { return }
        impactFrames.append(sample)
        impactFrames.removeAll { sample.t-$0.t>LiveImpactEstimator.retention }
        if impactFrames.count>150 { impactFrames.removeFirst(impactFrames.count-150) }
        if waitingForTiming,let first=impactFrames.first?.t,sample.t-first>=1.65,let total=scoreboardTotal {
            waitingForTiming=false
            impactPreviewText="着弾待機：合計 \(total) 点。次の得点更新を待っています。"
        }
        guard !impactComputing,let at=impactPending,sample.t>=at+LiveImpactEstimator.wait else { return }
        impactPending=nil
        let generation=impactJob, history=impactFrames, ticket=visionLifetime.current, total=impactTotal, delta=impactDelta
        let calibration=self.calibration
        impactComputing=true
        impactWorker.async { [weak self] in
            // Numeric scores do not participate in tip localization.
            let motion=LiveImpactEstimator.motion(history,scoreAt:at,config:cfg)
            let primary=motion.map { _ in LiveImpactEstimator.tipEvidence(history,clear:clear,scoreAt:at,config:cfg) }
            let lime=primary?.stable==nil ? LiveImpactEstimator.persistentLime(history,scoreAt:at,config:cfg) : nil
            let narrowed=lime.map { cue in
                LiveImpactEstimator.tipFromLime(history,clear:clear,scoreAt:at,config:cfg,flight:cue.flight)
            }
            let first=primary?.stable ?? narrowed?.stable
            let constrained:(stable:BoardPoint?,candidates:[BoardPoint])?
            if let delta,let calibration,let lime,first.map({calibration.canMatchObservedScore(delta,at:$0)}) != true {
                constrained=LiveImpactEstimator.tipFromLime(history,clear:clear,scoreAt:at,config:cfg,flight:lime.flight,
                    allowTip:{calibration.canMatchObservedScore(delta,at:$0)})
            } else { constrained=nil }
            let point=constrained?.stable ?? first
            // A stable fit already requires two time windows. A distinct-candidate
            // list can contain only one point after spatial deduplication.
            var candidates=(primary?.candidates ?? [])+(narrowed?.candidates ?? [])+(constrained?.candidates ?? [])
            if let stable=first { candidates.append(stable) }
            let coarse=calibration?.tripleBandSide(for:candidates)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.impactComputing=false
                guard self.impactJob==generation,self.live else { return }
                let validated=point.flatMap { candidate in
                    delta.flatMap { d in self.calibration?.canMatchObservedScore(d,at:candidate)==true ? candidate : nil }
                }
                self.impactPreviewPoint=validated;self.impactTripleSide=coarse
                self.measurementPoseAnchor=motion ?? lime?.firstVisibleS
                if let point=validated,let landing=try? self.calibration?.measure(point) {
                    self.measurementDistanceMM=landing.distanceMM
                    let label=constrained?.stable != nil ? "着弾候補（画像差分＋得点照合）" : primary?.stable==nil ? "着弾候補（羽＋画像差分）" : "着弾候補"
                    self.impactPreviewText=String(format:"%@：ブルから約 %.0f mm（未確認）",label,landing.distanceMM)
                    if let ticket,let delta,let representative=lime?.after ?? history.first(where:{$0.t>=at+0.55}),
                       self.impactProposals.count<24,
                       !self.impactProposals.contains(where:{$0.id==ticket.event}) {
                        self.impactProposals.append(.init(id:ticket.event,imagePoint:point,landing:landing,
                            tipFrameS:representative.t,opticalImpactS:motion,firstVisibleFlightS:lime?.firstVisibleS,
                            scoreObservedAtS:at,observedPoints:delta))
                    }
                } else {
                    if motion==nil {
                        let head=history.first?.t ?? at,tail=history.last?.t ?? at
                        let gap=zip(history,history.dropFirst()).map{$1.t-$0.t}.max() ?? 0
                        let detail=String(format:"得点前 %.2f 秒／得点後 %.2f 秒・最大間隔 %.0f ms",at-head,tail-at,gap*1000)
                        let why=head>at-1.25 || tail<at+1.60 ? "前後フレーム不足"
                            : gap>0.14 ? "盤面フレームに欠落" : "単一の着弾変化を確認できず"
                        self.impactPreviewText="着弾保留：\(why)（\(detail)）。Jev送信なし。"
                    } else { self.impactPreviewText="着弾保留：盤面変化は確認、先端は未確定。" }
                    let deltaPair=motion.flatMap { cue -> (ImpactSlice,ImpactSlice)? in
                        guard let a=history.last(where:{$0.t<=cue-0.35}),
                              let b=history.first(where:{$0.t>=cue+0.55}) else { return nil }
                        return (a,b)
                    }
                    let pts=constrained?.candidates.isEmpty==false ? (constrained?.candidates ?? [])
                        : narrowed?.candidates.isEmpty==false ? (narrowed?.candidates ?? []) : (primary?.candidates ?? [])
                    if let (pre,post)=lime.map({($0.before,$0.after)}) ?? deltaPair,(!pts.isEmpty || self.hasJevKey),let ticket,let total {
                        let window=history.filter { $0.t>=at-1.23 && $0.t<=at+1.63 }
                        self.visionImpact=(pre,post,cfg,pts,ticket,total,at,window,clear,lime?.flight,delta,motion,lime?.firstVisibleS);self.hasVisionImpact=true
                        if lime != nil { self.impactPreviewText="黄緑の羽の出現を確認。先端は未確定。Jevで探索できます。" }
                    }
                    if point != nil,let delta {
                        self.impactPreviewText="着弾保留：推定位置がDARTSLIVEの実得点 \(delta) 点と一致しません。"
                    }
                }
            }
        }
    }

    func setScoreRegion(_ region:ScoreRegion?) {
        discardJevScore();scoreRegion=region
        resetImpactReview()
        impactPending=nil; impactJob=UUID()
        impactPreviewPoint=nil; impactPreviewText=nil; lastStableScoreAt=nil
        resetScoreReading()
    }

    func resetScoreReading() {
        discardJevScore();scoreGeneration=UUID()
        scores=ScoreTransitions()
        lastScoreSample = -Double.infinity
        scoreboardTotal=nil
        scoreMisses=0;scoreReadable=false;lastGoodScoreAt=nil
        scoreboardText=scoreRegion==nil ? "得点欄を設定すると、表示中の合計を読み取ります。" : "得点欄の読み取り中。"
    }

    private func readScore(_ frame:BoardVideoFrame) {
        guard let region=scoreRegion,!scoreReading,
              frame.seconds-lastScoreSample>=0.145,
              let crop=region.crop(frame.image) else { return }
        scoreReading=true
        lastScoreSample=frame.seconds
        let generation=scoreGeneration
        let seconds=frame.seconds
        let reader=scoreOCR
        scoreQueue.async { [weak self] in
            let value=reader.read(crop)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scoreReading=false
                guard self.scoreGeneration==generation,self.live else { return }
                if let event=self.scores.accept(value,at:seconds) {
                    self.scoreboardTotal=event.displayedTotal
                    self.scoreImpact(event)
                }
                if let value,value==self.scoreboardTotal { self.lastGoodScoreAt=seconds }
                self.scoreMisses=value==nil ? self.scoreMisses+1 : 0
                let fresh=self.lastGoodScoreAt.map { seconds-$0<=0.5 } ?? false
                if fresh != self.scoreReadable { self.scoreReadable=fresh }
                if self.scoreMisses>=5 {
                    self.scoreboardText=self.scoreboardTotal==nil ? "得点欄を読めません。" : "得点欄を読めません。最後の読取値を表示しています。"
                }
                else if self.scoreboardTotal != nil { self.scoreboardText="得点欄の読取。投球への得点割り当ては行いません。" }
            }
        }
    }

    var landing: BoardLanding? { current.flatMap { p in calibration.flatMap { try? $0.measure(p) } } }
    var canChangeSource: Bool { throwsLog.isEmpty }
    var reviewedSetup: BoardSetupSnapshot? {
        guard live,let calibration,let frame,straight != nil else { return nil }
        return .init(calibration:calibration,frameWidth:frame.image.width,frameHeight:frame.image.height)
    }

    func useSetup(_ setup:BoardSetupSnapshot, referenceFrom model:BoardReviewModel) {
        guard live,canChangeSource else { return }
        clearCalibration()
        points=setup.calibration.landmarks
        diameter=setup.calibration.diameterMM
        calibration=setup.calibration
        setScoreRegion(model.scoreRegion)
        impactClear=model.impactClear
        impactSetup=model.impactSetup
        reference=model.reference
        baselineReady=reference != nil
        status="収録前に確認した補正を適用しました。"
    }

    struct Export: Encodable {
        let schemaVersion=1
        let mode="COUNT-UP"
        let videoTimeBasis:String
        let scoreMethod="camera_estimate_or_confirmed_dartslive_ocr_or_manual_score"
        let calibration:BoardCalibration?
        let throwsLog:[BoardThrow]
        let rounds:[BoardRound]
    }

    func choose(session: Bool) {
        guard canChangeSource else { status="記録中の投球を保存してから、別のウインドウで開いてください。"; return }
        let p=NSOpenPanel()
        p.canChooseDirectories=session; p.canChooseFiles = !session; p.allowsMultipleSelection=false
        if !session { p.allowedContentTypes=[.movie] }
        guard p.runModal() == .OK,let url=p.url else { return }
        live=false
        setScoreRegion(nil)
        clearCalibration()
        frame=nil; poses=[]; poseSources=0
        let video=session ? url.appendingPathComponent("mac.mov") : url
        source=video.lastPathComponent
        let asset=AVURLAsset(url:video)
        let request=UUID()
        revision=request; status="盤面映像を読み込み中"
        task?.cancel()
        task=Task {
            do {
                let duration=try await asset.load(.duration).seconds
                let tracks=try await asset.loadTracks(withMediaType:.video)
                guard let track=tracks.first,duration.isFinite,duration>0 else { throw BoardError.invalidThrow }
                let fps=try await track.load(.nominalFrameRate)
                guard self.revision==request, !Task.isCancelled else { return }
                stride=fps>0 ? 1/Double(fps) : 1/30
                range=max(0,duration-stride)
                gen=BoardVideo.generator(asset)
                if session {
                    poses=Self.readPoseSequences(url)
                    poseSources=poses.count
                }
                seek(0)
                status=session && poses.isEmpty ? "盤面映像は開けました。姿勢の時計合わせに必要なファイルがありません。" : "映像を開きました。盤面の基準点を指定してください。"
            } catch { if self.revision==request { self.status="盤面動画を開けませんでした。" } }
        }
    }

    func setLive() {
        guard canChangeSource else { status="保存済みの投球を維持するため、別の盤面ウインドウで開いてください。";return }
        task?.cancel(); gen=nil; poses=[]; poseSources=0
        range=0; position=0; frame=nil; recentFrames.removeAll(); live=true; source="ライブ・Mac時刻"
        clearCalibration()
        status="収録画面で盤面カメラを準備すると映ります。"
    }

    func incoming(_ image: BoardVideoFrame?) {
        guard live, let image else { return }
        frame=image
        if recentFrames.last?.seconds != image.seconds { recentFrames.append(image) }
        recentFrames.removeAll { image.seconds-$0.seconds>1.4 }
        if recentFrames.count>5 { recentFrames.removeFirst(recentFrames.count-5) }
        readScore(image)
        if autoRequested,image.seconds>=autoNextFrameAfter { autoRequested=false; detect(on:image) }
        process(image.image,seconds:image.seconds)
    }

    func requestAutoCalibration() {
        guard live,!autoSearching else { return }
        clearCalibration()
        autoAttempts=0
        if let frame { detect(on:frame) }
        else { autoRequested=true;status="盤面カメラの映像を待っています。" }
    }

    private func detect(on frame:BoardVideoFrame) {
        guard !autoSearching else { return }
        autoSearching=true
        autoAttempts += 1
        status="外周・ブル・盤面の目印を照合中…"
        let tag=revision,warp=self.warp
        worker.async {
            let sample=Result {
                let match=try BoardAutoCalibration.load(frame.image)
                guard let preview=warp.corrected(frame.image,by:match.calibration.map) else {
                    throw BoardError.calibration("正面補正を描画できませんでした。")
                }
                return (match,preview)
            }
            DispatchQueue.main.async {
                guard self.revision==tag else { return }
                self.autoSearching=false
                switch sample {
                case .success(let pair):
                    let (match,preview)=pair
                    self.calibration=match.calibration
                    self.points=match.calibration.landmarks
                    self.diameter=match.calibration.diameterMM
                    self.straight=preview
                    self.autoAgreement=match.agreement
                    self.status="盤面候補を検出。外周・ブル・リングが合っていれば［補正を確定］。"
                case .failure(let error):
                    if self.autoAttempts<3,error is BoardError {
                        self.autoRequested=true
                        self.autoNextFrameAfter=frame.seconds+0.15
                        self.status="次のフレームで盤面を照合中…"
                    } else {
                        self.status=(error as? BoardError)?.localizedDescription ?? "盤面の基準データを読み込めません。"
                    }
                }
            }
        }
    }

    func seek(_ seconds:Double) {
        guard !live,let gen else { return }
        let request=UUID()
        position=min(max(0,seconds),range)
        revision=request
        task?.cancel();gen.cancelAllCGImageGeneration()
        let at=position
        task=Task {
            do {
                let f=try await BoardVideo.frame(gen,at:at)
                guard self.revision==request, !Task.isCancelled else { return }
                frame=f; process(f.image,seconds:f.seconds)
            } catch {
                if self.revision==request,!Task.isCancelled { status="この位置のフレームを取得できませんでした。" }
            }
        }
    }

    func clearCalibration() {
        guard throwsLog.isEmpty else { status="この計測には既に投球があります。変更する場合は別の盤面ウインドウを使ってください。"; return }
        discardJevScore();revision=UUID();points=[]; calibration=nil; current=nil; straight=nil; reference=nil
        impactClear=nil; impactSetup=nil; stopImpactPreview(); resetImpactReview()
        autoAgreement=nil;autoRequested=false;autoSearching=false;autoAttempts=0;autoNextFrameAfter = -.infinity
        lastCandidate=nil; candidate=nil; candidateTime=nil;candidateSince=nil;baselineReady=false; impact=nil; lastTipFrame=nil;liveFeedback=nil
    }

    func pick(_ point: BoardPoint) {
        guard let frame else { return }
        if let calibration {
            current=point;lastTipFrame=frame.seconds
            if let hit=try? calibration.measure(point) {
                status=hit.nearBoundary ? "区画境界に近いため推定点は保留。実得点は入力できます。" : "先端を指定しました。［着弾を登録］で記録します。"
            }
            return
        }
        if points.count == BoardCalibration.labels.count { points.removeLast() }
        points.append(point)
        if points.count==BoardCalibration.labels.count {
            do {
                calibration=try BoardCalibration(points:points,diameterMM:diameter)
                status="補正済み。空の盤面を基準にすると映像の変化候補を表示できます。"
                process(frame.image,seconds:frame.seconds)
            } catch { status=error.localizedDescription }
        }
    }

    func saveReference(prepareLiveImpact:Bool=false) {
        guard let frame,calibration != nil, let luma=BoardChangeDetector.luma(frame.image) else { return }
        if prepareLiveImpact,let setup=reviewedSetup,let cfg=LiveImpactConfig(setup,tipMode:true) {
            let patches=recentFrames.compactMap { cfg.capture($0.image,at:$0.seconds) }
            impactClear=LiveImpactEstimator.emptyReference(patches)
            impactSetup=impactClear==nil ? nil : cfg
        }
        reference=luma; baselineReady=true; candidate=nil;lastCandidate=nil;candidateTime=nil;candidateSince=nil
        status="変化の比較元を保存しました（アプリ内のみ）。"
    }

    private func process(_ image: CGImage, seconds: Double) {
        guard let calibration, !processing else { return }
        let reference=self.reference
        let warp=self.warp
        let rev=revision
        processing=true
        worker.async {
            let corrected=warp.corrected(image,by:calibration.map)
            let next=reference.flatMap { old in BoardChangeDetector.luma(image).flatMap {
                BoardChangeDetector.candidate(before:old,after:$0,map:calibration.map)
            } }
            DispatchQueue.main.async {
                self.processing=false
                guard self.revision==rev else { return }
                self.straight=corrected
                if let next, let prior=self.lastCandidate, prior.distance(next)<0.025 {
                    self.candidate=next
                    self.candidateTime=self.candidateSince
                } else {
                    self.candidate=nil;self.candidateTime=nil
                    self.candidateSince=next == nil ? nil : seconds
                }
                self.lastCandidate=next
            }
        }
    }

    func keyImpact() {
        impact=frame?.seconds
        if impact != nil { status="この映像フレームの時刻を着弾の目安にしました。" }
    }

    func add(_ kind: BoardThrow.Kind, livePoseAt: ((Double)->[BoardPoseLink])? = nil) {
        guard !throwsLog.contains(where:{$0.round==round && $0.slot==slot}) else { status="そのラウンド・投順は記録済みです。"; return }
        let scoreText=observed.trimmingCharacters(in:.whitespacesAndNewlines)
        let score=Int(scoreText)
        guard scoreText.isEmpty || score != nil else { status="実得点は整数を入力してください。"; return }
        let hit=kind == .hit ? landing : nil
        do {
            let liveImpact=live ? (impact ?? candidateTime) : nil
            let tracked=liveImpact.flatMap { livePoseAt?($0) } ?? []
            let impact=liveImpact ?? self.impact
            let pair = tracked.isEmpty ? (impact.map { t in poses.flatMap { $0.preceding(t) } } ?? []) : tracked
            let entry=try BoardThrow(round:round,slot:slot,kind:kind,tipFrameS:kind == .hit ? lastTipFrame : nil,
                                    impactS:impact,imagePoint:kind == .hit ? current : nil,landing:hit,observedPoints:score,poses:pair)
            throwsLog.append(entry)
            if slot<3 { slot += 1 }
            else if round<8 { round += 1;slot=1 }
            if kind == .hit, let frame, let marked=lastTipFrame, abs(frame.seconds-marked)<0.5,
               reference != nil, let next=BoardChangeDetector.luma(frame.image) { reference=next }
            current=nil; observed=""; lastTipFrame=nil; self.impact=nil; candidate=nil;lastCandidate=nil
            if live {
                let phone=tracked.filter { $0.device=="iphone" }
                liveFeedback = liveImpact == nil ? "着弾時刻が未指定のため、フォームは照合していません。" : BoardLiveFeedback.text(phone)
            }
            candidateTime=nil;candidateSince=nil
            status="R\(entry.round)・第\(entry.slot)投を登録。\(pair.isEmpty ? "姿勢の紐づけなし。" : "着弾前の姿勢 \(pair.count) フレームを紐づけ。")"
        } catch { status=error.localizedDescription }
    }

    func decideProposal(_ id:UUID,accept:Bool,livePoseAt:((Double)->[BoardPoseLink])?) {
        guard let index=impactProposals.firstIndex(where:{$0.id==id}) else { return }
        let candidate=impactProposals[index]
        guard accept else {
            impactProposals.remove(at:index)
            status="この候補は記録しませんでした。";return
        }
        guard !throwsLog.contains(where:{$0.round==round && $0.slot==slot}) else {
            status="そのラウンド・投順は記録済みです。";return
        }
        do {
            let poses=candidate.poseAnchorS.map { livePoseAt?($0) ?? [] } ?? []
            let entry=try candidate.confirmed(round:round,slot:slot,poses:poses)
            throwsLog.append(entry)
            impactProposals.remove(at:index)
            if slot<3 { slot += 1 } else if round<8 { round += 1;slot=1 }
            current=nil;observed="";lastTipFrame=nil;impact=nil
            status="R\(entry.round)・第\(entry.slot)投を実得点\(candidate.observedPoints)点で記録しました。"
            if candidate.poseAnchorS==nil {
                liveFeedback="投球映像の時刻を特定できず、フォームは未照合。"
            } else if poses.isEmpty {
                liveFeedback="投球前の骨格は未受信。"
            } else if candidate.opticalImpactS==nil {
                liveFeedback="矢羽が見え始めた時刻を基準に、骨格 \(poses.count) フレームを記録。厳密な着弾時刻ではありません。"
            } else {
                liveFeedback=BoardLiveFeedback.text(poses.filter { $0.device=="iphone" })
            }
        } catch { status=error.localizedDescription }
    }

    func undo() {
        guard let p=throwsLog.popLast() else { return }
        round=p.round;slot=p.slot
        observed=p.observedPoints.map(String.init) ?? ""
        current=p.imagePoint;impact=p.impactS;lastTipFrame=p.tipFrameS
        status="最後の1投を取り消しました。"
    }

    func export() {
        let p=NSSavePanel()
        p.allowedContentTypes=[.json];p.nameFieldStringValue="posetrack-throws.json"
        guard p.runModal() == .OK,let url=p.url else { return }
        do {
            let enc=JSONEncoder();enc.outputFormatting=[.prettyPrinted,.sortedKeys]
            let data=try enc.encode(Export(videoTimeBasis:live ? "mac_monotonic_host_seconds" : "mac_video_pts_seconds",
                calibration:calibration,throwsLog:throwsLog,rounds:BoardRound.summarize(throwsLog)))
            try data.write(to:url,options:.atomic);status="投球とラウンドのJSONを保存しました。"
        } catch { status="JSONを保存できませんでした。" }
    }

    func linkCompletedRecording(_ folder: URL) {
        guard live else { return }
        let video=folder.appendingPathComponent("mac.mov")
        let timing=folder.appendingPathComponent("mac-timing.json")
        guard FileManager.default.fileExists(atPath:video.path),
              let data=try? Data(contentsOf:timing),
              let mac=try? JSONDecoder().decode(FirstFrame.self,from:data),
              mac.first_saved_frame_host_s.isFinite else { status="この収録のMac時刻がありません。"; return }
        let seq=Self.readPoseSequences(folder).map {
            BoardPoseSequence(device:$0.device,videoZeroOnMacS:$0.videoZeroOnMacS+mac.first_saved_frame_host_s,frames:$0.frames)
        }
        guard !seq.isEmpty else { status="収録の姿勢ファイルまたは時計差情報がありません。"; return }
        let sessionPath=folder.appendingPathComponent("three-sync-request.json")
        guard let sessionData=try? Data(contentsOf:sessionPath),
              let session=try? JSONDecoder().decode(PoseClocks.self,from:sessionData),
              let start=session.mac_requested_start_host_s else { return }
        let minT=mac.first_saved_frame_host_s
        let maxT=start+35
        poses=seq;poseSources=seq.count
        throwsLog=throwsLog.map { entry in
            guard let t=entry.poseAnchorS, t>=minT,t<=maxT else { return entry }
            return (try? BoardThrow(round:entry.round,slot:entry.slot,kind:entry.kind,tipFrameS:entry.tipFrameS,
                impactS:entry.impactS,imagePoint:entry.imagePoint,landing:entry.landing,observedPoints:entry.observedPoints,
                poses:seq.flatMap {$0.preceding(t)},scoreObservedAtS:entry.scoreObservedAtS,
                firstVisibleFlightS:entry.firstVisibleFlightS)) ?? entry
        }
        status="回収した骨格データを、記録した着弾時刻に照合しました。"
    }

    private struct FirstFrame: Decodable { let first_saved_frame_host_s: Double }
    private struct MobileInfo: Decodable { let capture_timing: FirstFrame }
    private struct PoseClocks: Decodable {
        struct Clock: Decodable { let remote_minus_mac_s: Double }
        let clocks:[String:Clock]
        let mac_requested_start_host_s:Double?
    }
    private static func readPoseSequences(_ folder: URL) -> [BoardPoseSequence] {
        let dec=JSONDecoder()
        func item<T:Decodable>(_ file:String,as: T.Type) -> T? {
            guard let data=try? Data(contentsOf:folder.appendingPathComponent(file)),data.count<256_000 else { return nil }
            return try? dec.decode(T.self,from:data)
        }
        guard let mac=item("mac-timing.json",as:FirstFrame.self),
              let clock=item("three-sync-request.json",as:PoseClocks.self) else { return [] }
        return ["iphone","ipad"].compactMap { dev in
            guard let offset=clock.clocks[dev]?.remote_minus_mac_s,offset.isFinite,
                  let run=item(dev+"-run.json",as:MobileInfo.self) else { return nil }
            let url=folder.appendingPathComponent(dev+"-landmarks.ndjson")
            guard let n=try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize,n>0,n<12_000_000,
                  let data=try? Data(contentsOf:url) else { return nil }
            let lines=data.split(separator:10)
            let frames=lines.compactMap { try? dec.decode(BoardPoseFrame.self,from:Data($0)) }
            guard frames.count==lines.count, !frames.isEmpty,
                  frames.allSatisfy({ $0.t_ms>=0 && $0.joints.count<=33 }),
                  zip(frames,frames.dropFirst()).allSatisfy({ $0.t_ms < $1.t_ms }) else { return nil }
            let zero=run.capture_timing.first_saved_frame_host_s-offset-mac.first_saved_frame_host_s
            return zero.isFinite ? .init(device:dev,videoZeroOnMacS:zero,frames:frames) : nil
        }
    }
}

struct BoardReviewView: View {
    @ObservedObject var model:BoardReviewModel
    var afterSourceChange: ((Bool)->Void)? = nil
    var synchronizedFolder: URL? = nil
    var calibrationOnly=false
    var livePoseAt: ((Double)->[BoardPoseLink])? = nil
    var recording=false
    @State private var editScoreCorners=false
    @State private var scoreLeft=""
    @State private var scoreTop=""
    @State private var scoreRight=""
    @State private var scoreBottom=""
    private var enteredScoreRegion: ScoreRegion? {
        ScoreRegion.percentCorners(scoreLeft,scoreTop,scoreRight,scoreBottom)
    }

    @State private var zoom=1.0
    @State private var pan=CGSize.zero
    @State private var pickingScore=false
    @State private var firstScoreCorner:BoardPoint?

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(calibrationOnly ? "録画前の盤面補正" : "盤面・投球の計測").font(.title.bold())
                if !calibrationOnly {
                    if let afterSourceChange {
                        Button("盤面カメラのライブ映像") { model.setLive();afterSourceChange(model.live) }.disabled(recording)
                    }
                    Button("盤面動画を開く…") { model.choose(session:false);afterSourceChange?(model.live) }.disabled(recording)
                    Button("3台の収録を開く…") { model.choose(session:true);afterSourceChange?(model.live) }.disabled(recording)
                }
                Text(model.source).foregroundStyle(.secondary)
            }
            HStack(alignment:.top,spacing:12) {
                VStack(alignment:.leading) {
                    HStack {
                        Text("撮影映像 · 外周とブルの認識位置").font(.headline)
                        Picker("拡大",selection:$zoom) {
                            Text("1×").tag(1.0);Text("2×").tag(2.0);Text("4×").tag(4.0);Text("8×").tag(8.0)
                        }.fixedSize().onChange(of:zoom) { _,_ in pan = .zero }
                    }
                    imagePanel
                }.frame(maxWidth:.infinity)
                VStack(alignment:.leading) {
                    Text("正面補正 · 盤面の実寸座標").font(.headline)
                    correctionPanel
                }.frame(maxWidth:.infinity)
            }.frame(height:300)
            if !model.live,model.range>0 {
                HStack {
                    Button("◀ 1フレーム") { model.seek(model.position-model.stride) }
                    Slider(value:Binding(get:{model.position},set:{model.seek($0)}),in:0...model.range)
                    Button("1フレーム ▶") { model.seek(model.position+model.stride) }
                    Text(String(format:"%.3f 秒",model.frame?.seconds ?? model.position)).monospacedDigit()
                }
            }
            HStack {
                if calibrationOnly {
                    Button("再検出") { model.requestAutoCalibration() }.disabled(model.autoSearching)
                    if model.autoSearching { ProgressView().controlSize(.small) }
                    if model.autoAgreement != nil { Text("提案：外周・ブル・リングを確認").foregroundStyle(.green) }
                } else if model.calibration==nil {
                    Text(BoardCalibration.labels[min(model.points.count,9)]).bold()
                    TextField("ダブル外径 mm",value:$model.diameter,format:.number).frame(width:78)
                    Text("外径 mm（実測値を優先）").font(.caption)
                } else if !calibrationOnly {
                    Button("変化の比較元を保存") { model.saveReference() }
                    if model.live { Text("紫：着弾の先端候補").font(.caption).foregroundStyle(.purple) }
                    else if model.baselineReady { Text("黄：映像差分候補（先端ではない）").font(.caption).foregroundStyle(.yellow) }
                    Button("現在の時刻を使う") { model.keyImpact() }
                    if let hint=model.candidateTime {
                        Button("変化候補の時刻を使う") { model.impact=hint }
                    }
                    if model.impact != nil { Text("着弾時刻あり").foregroundStyle(.green) }
                }
                if !calibrationOnly {
                    Button("補正をやり直す") { model.clearCalibration() }.disabled(!model.throwsLog.isEmpty || recording)
                }
            }
            if model.live {
                HStack {
                    Button(pickingScore ? "範囲指定をやめる" : "得点欄を設定") {
                        pickingScore.toggle(); firstScoreCorner=nil
                        if pickingScore { zoom=1; pan = .zero }
                    }.disabled(model.frame==nil)
                    if !recording {
                        Button("得点枠を数値指定…") {
                            editScoreCorners.toggle()
                            pickingScore=false;firstScoreCorner=nil
                            if let r=model.scoreRegion?.rect {
                                scoreLeft=String(format:"%.2f",r.minX*100);scoreTop=String(format:"%.2f",r.minY*100)
                                scoreRight=String(format:"%.2f",r.maxX*100);scoreBottom=String(format:"%.2f",r.maxY*100)
                            }
                        }.disabled(model.frame==nil)
                    }
                    if model.hasJevKey && !recording && !pickingScore {
                        if model.jevScoreSearch != nil {
                            Button("青い範囲を送って検索") { model.searchJevScore() }.disabled(model.visionBusy)
                            Button("取り消す") { model.discardJevScore() }.disabled(model.visionBusy)
                        } else if model.jevScoreCandidate != nil {
                            Button("緑の得点枠を適用") { model.applyJevScore() }.disabled(model.visionBusy)
                            Button("元の枠を維持") { model.discardJevScore() }.disabled(model.visionBusy)
                        } else {
                            Button("Jevで得点欄を探す…") { model.prepareJevScoreSearch() }.disabled(model.visionBusy || model.calibration==nil)
                        }
                    }
                    if model.hasVisionKey && !model.hasJevKey && !recording && model.scoreRegion != nil {
                        Button("AIで得点枠を確認") { model.refineScoreWithVision() }.disabled(model.visionBusy || pickingScore).help("選択済みの得点部分だけを OpenAI Decisions に送ります。")
                    }
                    if let total=model.scoreboardTotal {
                        Text("DARTSLIVE 合計 \(total) 点").bold().monospacedDigit()
                    }
                    Text(pickingScore
                         ? (firstScoreCorner==nil ? "数字の左上をクリック" : "数字の右下をクリック")
                         : model.scoreboardText).font(.caption)
                }
            }
            if model.live && editScoreCorners && !recording {
                HStack {
                    Text("映像の左上からの位置（%）").font(.caption)
                    TextField("左%",text:$scoreLeft).frame(width:72).accessibilityLabel("得点枠 左パーセント")
                    TextField("上%",text:$scoreTop).frame(width:72).accessibilityLabel("得点枠 上パーセント")
                    TextField("右%",text:$scoreRight).frame(width:72).accessibilityLabel("得点枠 右パーセント")
                    TextField("下%",text:$scoreBottom).frame(width:72).accessibilityLabel("得点枠 下パーセント")
                    Button("数値の得点枠を適用") {
                        guard let region=enteredScoreRegion else { return }
                        model.setScoreRegion(region);editScoreCorners=false
                    }.disabled(enteredScoreRegion==nil)
                }
            }
            if let hint=model.visionHint { Text(hint).font(.caption) }
            if let candidateText=model.impactPreviewText, !calibrationOnly,!model.currentImpactHasVisionResult {
                HStack {
                    Text(candidateText).font(.callout.bold()).foregroundStyle(.purple)
                    if model.canReviewImpact && model.hasVisionImpact {
                        Button(model.hasJevKey ? "Jevに送る範囲を確認…" : "AIで着弾候補を確認") { model.reviewImpactWithVision() }.disabled(model.visionBusy).help("盤面だけの投球前後の画像を設定済みのAIに送ります。人や手が盤面に重なっている場合は送らないでください。")
                    }
                }
            }
            if !calibrationOnly,let score=model.measurementScore {
                VStack(alignment:.leading,spacing:4) {
                    Text("今回の実得点：\(score) 点（DARTSLIVE）")
                    Text("先端・ブルからの距離："+(model.measurementDistanceMM.map {
                        String(format:"約 %.0f mm（候補）",$0)
                    } ?? "未確定"))
                    if let side=model.impactTripleSide,let range=model.measurementDistanceRange {
                        Text(String(format:"ゾーン：%@（盤面上の範囲 約 %.0f〜%.0f mm）",side.rawValue,range.lowerBound,range.upperBound))
                    } else { Text("ゾーン：未確定") }
                    if let t=model.measurementPoseAnchor {
                        let frames=livePoseAt?(t) ?? []
                        let phone=frames.filter{$0.device=="iphone"},pad=frames.filter{$0.device=="ipad"}
                        Text("投球前の姿勢（映像の変化時点に照合）：iPhone \(phone.count)、iPad \(pad.count) フレーム")
                        if !phone.isEmpty || !pad.isEmpty {
                            Text("右肩・肘・手首が揃ったフレーム：iPhone \(BoardPoseSummary.rightArmVisibleCount(phone))、iPad \(BoardPoseSummary.rightArmVisibleCount(pad))")
                            let elbow = BoardPoseSummary.rightElbowVerticalTravel(phone).map {
                                String(format:"iPhone映像で画面高の %.1f%%", $0)
                            } ?? BoardPoseSummary.rightElbowVerticalTravel(pad).map {
                                String(format:"iPad映像で画面高の %.1f%%", $0)
                            }
                            Text("右肘の上下幅（肩基準）："+(elbow ?? "フレーム不足または画角外のため判定保留"))
                        } else { Text("姿勢：映像時刻は特定、端末の骨格フレームは未受信") }
                    } else { Text("姿勢：投球の映像時刻を特定できず未照合") }
                }.font(.callout).frame(maxWidth:.infinity,alignment:.leading)
            }
            if !calibrationOnly && model.jevImpactImages.count==2 {
                HStack(spacing:12) {
                    ForEach(model.jevImpactImages.indices,id:\.self) { i in
                        VStack {
                            Text(i==0 ? "送信画像：投球前" : "送信画像：投球後").font(.caption)
                            Image(decorative:model.jevImpactImages[i],scale:1,orientation:.up)
                                .resizable().scaledToFit().frame(width:125,height:100)
                        }
                    }
                    VStack(alignment:.leading) {
                        Text("手や人が映っていなければ、写っている範囲だけを送信します。").font(.caption)
                        Button("この範囲でJevを実行") { model.reviewImpactWithJev() }.disabled(model.visionBusy || recording)
                        Button("画像を閉じる") { model.cancelImpactPreview() }
                    }
                }
            }
            if !calibrationOnly {
                ForEach(model.visionResults) { result in
                    Text(result.text).font(.callout.bold()).foregroundStyle(.purple)
                }
            }
            if !calibrationOnly,let candidate=model.impactProposals.first {
                HStack {
                    Text("未確認 \(model.impactProposals.count)投 · 実得点 \(candidate.observedPoints)点 · ブルから約 \(Int(candidate.landing.distanceMM.rounded())) mm")
                        .font(.callout.bold())
                    Button("候補をこの投球として記録") { model.decideProposal(candidate.id,accept:true,livePoseAt:livePoseAt) }
                    Button("この候補を見送る") { model.decideProposal(candidate.id,accept:false,livePoseAt:livePoseAt) }
                }
            }
            if calibrationOnly {
                Text("盤面に何も刺さっていない状態で、外周とブルが合うことを見て確認してください。")
                Text(model.status).font(.callout)
            } else {
                if let hit=model.landing {
                    Text("\(hit.sector)  ·  \(hit.estimatedPoints.map { "\($0)点（推定）" } ?? "推定点は保留")  ·  ブルから \(hit.distanceMM,format:.number.precision(.fractionLength(1))) mm")
                        .font(.title3.bold()).monospacedDigit()
                }
                if let feedback=model.liveFeedback { Text(feedback).font(.callout.bold()) }
                HStack {
                    Stepper("R\(model.round)",value:$model.round,in:1...8).fixedSize()
                    Stepper("第\(model.slot)投",value:$model.slot,in:1...3).fixedSize()
                    TextField("実得点（任意）",text:$model.observed).frame(width:100)
                    Button("着弾を登録") { model.add(.hit,livePoseAt:livePoseAt) }.disabled(model.landing==nil)
                    Button("盤外・弾かれ") { model.add(.miss) }.disabled(model.frame==nil)
                    Button("不明として記録") { model.add(.unknown) }.disabled(model.frame==nil)
                    Button("1投取り消す") { model.undo() }.disabled(model.throwsLog.isEmpty)
                    Button("JSONを書き出す…") { model.export() }.disabled(model.throwsLog.isEmpty)
                    if let synchronizedFolder,model.live,!recording {
                        Button("回収した姿勢を照合") { model.linkCompletedRecording(synchronizedFolder) }
                    }
                }
                ScrollView {
                    VStack(alignment:.leading,spacing:4) {
                        ForEach(BoardRound.summarize(model.throwsLog),id:\.round) { r in
                            Text("R\(r.round)  \(r.recordedThrows)/3投  推定計 \(r.estimatedTotal.map(String.init) ?? "未確定")  実得点計 \(r.observedTotal.map(String.init) ?? "未入力")")
                                .font(.callout.bold())
                        }
                        ForEach(model.throwsLog) { item in
                            let distance=item.landing.map { String(format:"%.1f mm",$0.distanceMM) } ?? "距離なし"
                            Text("R\(item.round)-\(item.slot)  \(item.landing?.sector ?? (item.kind == .miss ? "盤外" : "不明"))  ·  \(item.observedPoints.map { "実得点 \($0)点" } ?? item.estimatedPoints.map { "推定 \($0)点" } ?? "得点なし")  ·  \(distance)  ·  姿勢 \(item.poses.count) フレーム")
                                .font(.caption.monospacedDigit())
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(minHeight:35)
                Text(model.status).font(.callout)
                Text("実得点はDARTSLIVEの読取または手入力。着弾時刻が取れた投球だけ姿勢を照合します。").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(18)
    }

    private var imagePanel: some View {
        GeometryReader { geo in
            ZStack(alignment:.topLeading) {
                Color.black
                if let frame=model.reviewImage {
                    let original=fitted(frame.image,size:geo.size)
                    let pivot=zoom>1 && model.points.count>=5 ? model.points[4] : .init(x:0.5,y:0.5)
                    let w=original.width*zoom,h=original.height*zoom
                    let f=CGRect(x:geo.size.width/2-w*pivot.x+pan.width,y:geo.size.height/2-h*pivot.y+pan.height,width:w,height:h)
                    // Render into the preview viewport. Never create an oversized SwiftUI view:
                    // clipping its drawing alone does not constrain pointer hit testing.
                    Canvas { context,size in
                        var c=context
                        c.clip(to:Path(CGRect(origin:.zero,size:size)))
                        let image=c.resolve(Image(decorative:frame.image,scale:1,orientation:.up))
                        c.draw(image,in:f)
                        let outlinePoints:[CGPoint]
                        if let cal=model.calibration {
                            outlinePoints=(0..<72).compactMap { i in
                                let angle=Double(i)*2 * .pi/72
                                return cal.map.sourcePoint(.init(x:sin(angle),y:-cos(angle))).map { viewPoint($0,f) }
                            }
                        } else { outlinePoints=model.points.prefix(4).map { viewPoint($0,f) } }
                        if outlinePoints.count>=2 {
                            var outline=Path();outline.addLines(outlinePoints)
                            if outlinePoints.count>=4 { outline.closeSubpath() }
                            c.stroke(outline,with:.color(.mint),style:.init(lineWidth:1.5,dash:[4,3]))
                        }
                        if let center=model.calibration?.map.sourcePoint(.init(x:0,y:0)) {
                            let pos=viewPoint(center,f)
                            var cross=Path()
                            cross.move(to:.init(x:pos.x-8,y:pos.y));cross.addLine(to:.init(x:pos.x+8,y:pos.y))
                            cross.move(to:.init(x:pos.x,y:pos.y-8));cross.addLine(to:.init(x:pos.x,y:pos.y+8))
                            c.stroke(cross,with:.color(.cyan),lineWidth:2)
                        }
                        for (i,p) in model.points.enumerated() {
                            let at=viewPoint(p,f)
                            dot(c,at,i==4 ? .cyan : .mint, i==4 ? 6 : 3)
                        }
                        if let rect=model.scoreRegion?.rect {
                            let mark=CGRect(x:f.minX+rect.minX*f.width,y:f.minY+rect.minY*f.height,
                                            width:rect.width*f.width,height:rect.height*f.height)
                            c.stroke(Path(mark),with:.color(.orange),style:.init(lineWidth:1.5,dash:[4,2]))
                        }
                        for (rect,color) in [(model.jevScoreSearch,Color.cyan),(model.jevScoreCandidate?.rect,Color.green)] {
                            if let rect {
                                let mark=CGRect(x:f.minX+rect.minX*f.width,y:f.minY+rect.minY*f.height,
                                                width:rect.width*f.width,height:rect.height*f.height)
                                c.stroke(Path(mark),with:.color(color),style:.init(lineWidth:2,dash:[5,3]))
                            }
                        }
                        if let first=firstScoreCorner { dot(c,viewPoint(first,f),.orange,4) }
                        if let point=model.impactPreviewPoint { dot(c,viewPoint(point,f),.purple,7) }
                        if !model.live,let p=model.candidate { dot(c,viewPoint(p,f),.yellow,7) }
                        if let p=model.current ?? model.lastLandingPoint { dot(c,viewPoint(p,f),.pink,5) }
                    }.allowsHitTesting(false)
                    Color.clear.frame(width:geo.size.width,height:geo.size.height)
                        .contentShape(.interaction,Rectangle()).gesture(DragGesture(minimumDistance:0).onEnded { v in
                        if abs(v.translation.width)>=6 || abs(v.translation.height)>=6 {
                            if zoom>1 {
                                pan.width=min(w*pivot.x,max(-w*(1-pivot.x),pan.width+v.translation.width))
                                pan.height=min(h*pivot.y,max(-h*(1-pivot.y),pan.height+v.translation.height))
                            }
                            return
                        }
                        guard CGRect(origin:.zero,size:geo.size).contains(v.location),
                              f.contains(v.location) else { return }
                        let point=BoardPoint(x:(v.location.x-f.minX)/f.width,y:(v.location.y-f.minY)/f.height)
                        if pickingScore {
                            if let first=firstScoreCorner {
                                let rect=CGRect(x:min(first.x,point.x),y:min(first.y,point.y),
                                    width:abs(first.x-point.x),height:abs(first.y-point.y))
                                if let region=ScoreRegion(rect) {
                                    model.setScoreRegion(region);pickingScore=false
                                }
                                firstScoreCorner=nil
                            } else { firstScoreCorner=point }
                            return
                        }
                        if !calibrationOnly { model.pick(point) }
                    })
                } else { Text("映像待ち").foregroundStyle(.white).position(x:geo.size.width/2,y:geo.size.height/2) }
            }.frame(width:geo.size.width,height:geo.size.height)
             .clipped()
             .contentShape(.interaction,Rectangle())
        }
    }

    private var correctionPanel: some View {
        GeometryReader { geo in
            let length=min(geo.size.width,geo.size.height)
            let center=CGPoint(x:geo.size.width/2,y:geo.size.height/2)
            let radius=length/2.1
            ZStack {
                Color.black
                if let image=model.straight {
                    Image(decorative:image,scale:1,orientation:.up).resizable()
                        .frame(width:length,height:length)
                }
                if let c=model.calibration {
                    Canvas { ctx,_ in
                        for r in c.ringRadii+[1] {
                            let v=radius*r
                            ctx.stroke(Path(ellipseIn:CGRect(x:center.x-v,y:center.y-v,width:v*2,height:v*2)),with:.color(.mint.opacity(0.72)),lineWidth:1)
                        }
                        for index in 0..<20 {
                            let a=(Double(index)-0.5)*Double.pi/10
                            var p=Path()
                            p.move(to:.init(x:center.x+sin(a)*radius*c.ringRadii[1],y:center.y-cos(a)*radius*c.ringRadii[1]))
                            p.addLine(to:.init(x:center.x+sin(a)*radius,y:center.y-cos(a)*radius))
                            ctx.stroke(p,with:.color(.mint.opacity(0.55)),lineWidth:0.8)
                        }
                        dot(ctx,center,.cyan,4)
                        if let p=(model.current ?? model.lastLandingPoint).flatMap({c.map.transform($0)}) {
                            dot(ctx,.init(x:center.x+p.x*radius,y:center.y+p.y*radius),.pink,5)
                        }
                        if !model.live,let p=model.candidate.flatMap({c.map.transform($0)}) {
                            dot(ctx,.init(x:center.x+p.x*radius,y:center.y+p.y*radius),.yellow,7)
                        }
                    }
                } else { Text(calibrationOnly ? "盤面を照合すると補正を表示" : "基準10点を指定すると補正を表示").foregroundStyle(.white) }
            }.clipped()
        }
    }

    private func fitted(_ image:CGImage,size:CGSize)->CGRect {
        let s=min(size.width/CGFloat(image.width),size.height/CGFloat(image.height))
        let w=CGFloat(image.width)*s,h=CGFloat(image.height)*s
        return CGRect(x:(size.width-w)/2,y:(size.height-h)/2,width:w,height:h)
    }
    private func viewPoint(_ p:BoardPoint,_ rect:CGRect)->CGPoint {
        .init(x:rect.minX+p.x*rect.width,y:rect.minY+p.y*rect.height)
    }
    private func dot(_ c:GraphicsContext,_ p:CGPoint,_ color:Color,_ r:Double) {
        c.stroke(Path(ellipseIn:CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r)),with:.color(color),lineWidth:2)
    }
}

struct OfflineBoardReviewWindow: View {
    @StateObject private var model=BoardReviewModel()
    var body:some View { BoardReviewView(model:model) }
}
