import CoreVideo
import Foundation

extension SideReleaseDetector.Pixels {
    /// Read the requested rectangle from the same source buffer used for pose.
    /// The copy remains valid after capture releases the source buffer.
    static func copyBGRA(_ source: CVPixelBuffer, area: SideReleaseDetector.Area,
                         setup: LivePoseStream.Setup) -> Self? {
        guard setup.isValid, setup.view == .side,
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(source) == setup.basis.width,
              CVPixelBufferGetHeight(source) == setup.basis.height,
              area.fits(width: setup.basis.width, height: setup.basis.height),
              area.width * area.height <= 160_000,
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        let sourceStride = CVPixelBufferGetBytesPerRow(source)
        guard let base = CVPixelBufferGetBaseAddress(source), sourceStride >= setup.basis.width * 4 else { return nil }
        let rowBytes = area.width * 4
        var bgra = Data(count: rowBytes * area.height)
        bgra.withUnsafeMutableBytes { target in
            guard let destination = target.baseAddress else { return }
            for row in 0..<area.height {
                let from = base.advanced(by: (area.y + row) * sourceStride + area.x * 4)
                destination.advanced(by: row * rowBytes).copyMemory(from: from, byteCount: rowBytes)
            }
        }
        return .init(area: area, bytesPerRow: rowBytes, bgra: bgra)
    }
}
