import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// Shared canvas for the instrument H.264 outputs. Used only on the output queue.
final class InstrumentVideoCanvas {
    private var compositor: CIContext?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var bufferPool: CVPixelBufferPool?
    private var bufferPoolSize = (0, 0)

    func reset() {
        bufferPool = nil
        bufferPoolSize = (0, 0)
        compositor?.clearCaches()
        compositor = nil
    }

    private func ensureCompositor() -> CIContext {
        if let compositor { return compositor }
        let created = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        compositor = created
        return created
    }

    private enum CanvasError: LocalizedError {
        case allocation(CVReturn)
        var errorDescription: String? {
            switch self { case .allocation(let status): "无法分配车机缩放画面（\(status)）" }
        }
    }

    private func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        if bufferPool == nil || bufferPoolSize != (width, height) {
            var pool: CVPixelBufferPool?
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            guard status == kCVReturnSuccess, let pool else { throw CanvasError.allocation(status) }
            bufferPool = pool
            bufferPoolSize = (width, height)
        }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, bufferPool!, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw CanvasError.allocation(status) }
        return buffer
    }

    func fittedImage(_ image: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
        if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
        let buffer = try makeBuffer(width: width, height: height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let context = ensureCompositor()
        autoreleasepool {
            context.render(fittedCanvas(image, in: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        }
        return buffer
    }

    func fittedCanvas(_ image: CVPixelBuffer, in bounds: CGRect) -> CIImage {
        let source = CIImage(cvPixelBuffer: image)
        if source.extent == bounds { return source }
        let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2,
            y: (bounds.height - scaled.extent.height) / 2))
        return positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
    }
}
