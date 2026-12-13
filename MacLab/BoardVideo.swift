import AVFoundation
import CoreImage
import SwiftUI
import Combine

struct BoardVideoFrame {
    let image: CGImage
    let seconds: Double
}

final class BoardFeed: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var latest: BoardVideoFrame?
    let impactSamples=PassthroughSubject<ImpactSlice,Never>()
    let queue = DispatchQueue(label:"board.frame.sample",qos:.utility)
    let output = AVCaptureVideoDataOutput()
    private let context = CIContext(options:[.cacheIntermediates:false])
    private var last = -1.0
    private var busy = false
    private var active = false
    private var generation = 0
    private var impactConfig:LiveImpactConfig?
    private var impactGeneration=0
    private var lastImpact = -Double.infinity
    private var impactBusy=false
    weak var session: AVCaptureSession?
    var onSample: ((CMSampleBuffer) -> Void)?

    override init() {
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self,queue:queue)
    }
    func setActive(_ flag: Bool) {
        if !flag { latest = nil }
        queue.async { self.active=flag; self.generation += 1; self.last = -1; self.lastImpact = -.infinity }
    }
    func setImpactConfig(_ config:LiveImpactConfig?) {
        queue.async { self.impactConfig=config; self.impactGeneration+=1; self.lastImpact = -.infinity }
    }

    private func captureImpact(_ full:CIImage,at seconds:Double) {
        guard let cfg=impactConfig,!impactBusy,seconds-lastImpact>=0.027 else { return }
        let source=full.extent
        let sx=source.width/CGFloat(cfg.width),sy=source.height/CGFloat(cfg.height)
        guard abs(sx-sy)<0.004 else { return }
        let roi=CGRect(x:source.minX+cfg.crop.minX*sx,
                       y:source.minY+(CGFloat(cfg.height)-cfg.crop.maxY)*sy,
                       width:cfg.crop.width*sx,height:cfg.crop.height*sy).integral
        guard source.contains(roi),let image=context.createCGImage(full,from:roi),
              let sample=LiveImpactConfig.captureCropped(image,w:cfg.w,h:cfg.h,at:seconds) else { return }
        lastImpact=seconds
        impactBusy=true
        let g=generation,k=impactGeneration
        DispatchQueue.main.async {
            self.queue.async {
                self.impactBusy=false
                guard self.active,g==self.generation,k==self.impactGeneration else { return }
                DispatchQueue.main.async { self.impactSamples.send(sample) }
            }
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onSample?(sampleBuffer)
        guard active, let seconds=LabClock.captureHostTime(sampleBuffer.presentationTimeStamp,clock:session?.synchronizationClock),
              let p=CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let full=CIImage(cvPixelBuffer:p)
        captureImpact(full,at:seconds)
        guard !busy,last < 0 || seconds-last >= 0.16 else { return }
        last=seconds
        let scale=min(1,1920/max(full.extent.width,full.extent.height))
        let raw=full.transformed(by:.init(scaleX:scale,y:scale))
        guard !raw.extent.isEmpty, let cg=context.createCGImage(raw,from:raw.extent) else { return }
        busy=true
        let g=generation
        DispatchQueue.main.async {
            self.queue.async {
                self.busy=false
                guard self.active,g==self.generation else { return }
                DispatchQueue.main.async { self.latest = .init(image:cg,seconds:seconds) }
            }
        }
    }
}

enum BoardVideo {
    static func frame(_ gen: AVAssetImageGenerator, at seconds: Double) async throws -> BoardVideoFrame {
        let result = try await gen.image(at:CMTime(seconds:seconds,preferredTimescale:60_000))
        return .init(image:result.image,seconds:result.actualTime.seconds)
    }
    static func generator(_ asset: AVAsset) -> AVAssetImageGenerator {
        let gen = AVAssetImageGenerator(asset:asset)
        gen.appliesPreferredTrackTransform=true
        gen.maximumSize=CGSize(width:1440,height:1440)
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        return gen
    }
}

struct BoardWarp {
    let context = CIContext(options:[.cacheIntermediates:false])
    func corrected(_ image: CGImage, by map: BoardHomography) -> CGImage? {
        let keys=["inputTopLeft","inputTopRight","inputBottomRight","inputBottomLeft"]
        let corners=[(-1.05,-1.05),(1.05,-1.05),(1.05,1.05),(-1.05,1.05)]
        guard let filter = CIFilter(name:"CIPerspectiveCorrection") else { return nil }
        filter.setValue(CIImage(cgImage:image),forKey:kCIInputImageKey)
        for (key,p) in zip(keys,corners) {
            guard let q=map.sourcePoint(.init(x:p.0,y:p.1)),abs(q.x)<3,abs(q.y)<3 else { return nil }
            filter.setValue(CIVector(x:q.x*Double(image.width),y:(1-q.y)*Double(image.height)),forKey:key)
        }
        guard let ci=filter.outputImage,ci.extent.width>2,ci.extent.height>2,
              ci.extent.width<=4000,ci.extent.height<=4000 else { return nil }
        let box=ci.extent
        let out=ci.transformed(by:.init(translationX:-box.minX,y:-box.minY))
            .transformed(by:.init(scaleX:480/box.width,y:480/box.height))
        return context.createCGImage(out,from:CGRect(x:0,y:0,width:480,height:480))
    }
}

struct BoardChangeDetector {
    static let w=96, h=64
    static func luma(_ image: CGImage) -> [UInt8]? {
        var a=[UInt8](repeating:0,count:w*h)
        let ok=a.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx=CGContext(data:raw.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                                    space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            return true
        }
        return ok ? a : nil
    }
    static func candidate(before: [UInt8],after: [UInt8],map: BoardHomography) -> BoardPoint? {
        guard before.count==w*h, after.count==w*h else { return nil }
        var diffs:[(BoardPoint,Int)]=[]
        for y in 0..<h { for x in 0..<w {
            let p=BoardPoint(x:(Double(x)+0.5)/Double(w),y:(Double(y)+0.5)/Double(h))
            guard let q=map.transform(p),q.radius<1.03 else { continue }
            let i=y*w+x
            diffs.append((p,Int(after[i])-Int(before[i])))
        }}
        guard diffs.count>=60 else { return nil }
        let ordered=diffs.map{$0.1}.sorted()
        let shift=ordered[ordered.count/2]
        let hits=diffs.filter{ abs($0.1-shift)>28 }.map{$0.0}
        // Suppress hand occlusion / camera shift. The centroid is not a claim about tip position.
        guard hits.count>=3,hits.count<=max(7,diffs.count/13),
              let l=hits.map(\.x).min(),let r=hits.map(\.x).max(),
              let t=hits.map(\.y).min(),let b=hits.map(\.y).max(),r-l<0.17,b-t<0.23 else { return nil }
        return .init(x:hits.map(\.x).reduce(0,+)/Double(hits.count),y:hits.map(\.y).reduce(0,+)/Double(hits.count))
    }
}
