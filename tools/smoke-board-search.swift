import Foundation
import CoreGraphics
import ImageIO
@main struct BoardSearchSmoke {
    static func main() throws {
        let d=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let model=try JSONDecoder().decode(BoardReferenceDescriptor.self,from:Data(contentsOf:d.appendingPathComponent("board.json")))
        guard let source=CGImageSourceCreateWithURL(d.appendingPathComponent("board.png") as CFURL,nil),
              let ref=CGImageSourceCreateImageAtIndex(source,0,nil) else { fatalError("reference missing") }
        let w=model.source[0],h=model.source[1]
        for dx in [0,-174,174] {
            let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                            space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
            c.setFillColor(gray:0.22,alpha:1);c.fill(CGRect(x:0,y:0,width:w,height:h))
            c.draw(ref,in:CGRect(x:model.crop[0]+dx,y:h-model.crop[1]-model.crop[3]-36,
                                 width:model.crop[2],height:model.crop[3]))
            let fit=try BoardAutoCalibration.locate(c.makeImage()!,reference:ref,descriptor:model)
            let center=fit.calibration.landmarks[4],old=model.anchors[4]
            guard abs(center.x-(old.x+Double(dx)/Double(w)))<0.01,
                  abs(center.y-(old.y+36/Double(h)))<0.01 else { fatalError("wrong center") }
            print("center confirmed with horizontal shift \(dx) px")
        }
    }
}
