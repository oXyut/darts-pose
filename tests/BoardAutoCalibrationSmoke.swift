import CoreGraphics
import Foundation
import ImageIO
@main enum AutoBoardSmoke {
 static func main() throws {
  let a=CommandLine.arguments
  guard a.count>=4 else {fatalError("auto-cal smoke: reference directory and at least two image cases")}
  let ref=URL(fileURLWithPath:a[1],isDirectory:true)
  let decoder=JSONDecoder()
  let fixture=try decoder.decode(BoardReferenceDescriptor.self,from:Data(contentsOf:ref.appendingPathComponent("board.json")))
  for spec in a.dropFirst(2) {
   let neg=spec.hasPrefix("!")
   let path=neg ? String(spec.dropFirst()) : spec
   guard let src=CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),let img=CGImageSourceCreateImageAtIndex(src,0,nil) else { fatalError("image not readable") }
   let timer=Date()
   do {
    let result=try BoardAutoCalibration.load(img,directory:ref)
    precondition(!neg,"unsafe negative case passed")
    let points=result.calibration.landmarks
    let center=points[4]
    let offset=hypot((center.x-fixture.anchors[4].x)*Double(img.width),(center.y-fixture.anchors[4].y)*Double(img.height))
    if path.contains("same-angle") {
        precondition(offset<5,"wrong center on original camera")
    }
    if path.contains("affine") {
        let expectedX=(fixture.anchors[4].x*2112-96+26)/1920
        let expectedY=(fixture.anchors[4].y*1188-54-20)/1080
        let err=hypot((center.x-expectedX)*1920,(center.y-expectedY)*1080)
        precondition(err<6,"wrong center after pan and zoom")
        print("affine center error px",err)
    }
    print("MATCH",String(format:"agreement=%.3f center_delta_px=%.1f seconds=%.3f",result.agreement,offset,Date().timeIntervalSince(timer)))
   } catch {
    guard neg else { throw error }
    print("REJECTED",String(format:"seconds=%.3f",Date().timeIntervalSince(timer)))
   }
  }
 }
}
