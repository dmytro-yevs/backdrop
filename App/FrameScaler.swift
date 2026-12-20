import CoreVideo
import VideoToolbox

/// Copies frames into buffers of the fixed size a model expects. Not thread-safe.
final class FrameScaler {
    private let pool: CVPixelBufferPool
    private var session: VTPixelTransferSession?

    init(width: Int, height: Int) {
        pool = Self.pool(width: width, height: height, format: kCVPixelFormatType_32BGRA)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
    }

    func scaled(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        guard let session, let target = Self.buffer(from: pool), VTPixelTransferSessionTransferImage(session, from: frame, to: target) == noErr else { return nil }
        return target
    }

    static func pool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        return pool!
    }

    static func buffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}
