import CoreML
import CoreVideo
import simd

/// Takes things behind the person out of their mask, such as a coat on the wall that touches their
/// outline. A thing goes only if it is far away and looks like the background seen there before, so a
/// raised hand stays even when its distance is misjudged. Not thread-safe.
final class SceneDepth {
    private static let width = 280, height = 168

    private let model: MLModel
    private let scaler = FrameScaler(width: SceneDepth.width, height: SceneDepth.height)
    /// The room without the person, learned where the mask is empty. Negative where not seen yet.
    private var room = [SIMD3<Float>](repeating: SIMD3(repeating: -1), count: SceneDepth.width * SceneDepth.height)

    init() throws {
        guard let url = Bundle.main.url(forResource: "SceneDepth", withExtension: "mlmodelc") else { throw CocoaError(.fileNoSuchFile) }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Changes `mask` in place. Leaves it as it is when the distances are unclear.
    func removeFar(from mask: CVPixelBuffer, frame: CVPixelBuffer) {
        guard let input = scaler.scaled(frame),
              let provider = try? MLDictionaryFeatureProvider(dictionary: ["src": MLFeatureValue(pixelBuffer: input)]),
              let depth = try? model.prediction(from: provider).featureValue(for: "depth")?.multiArrayValue else { return }
        let width = Self.width, height = Self.height
        let stride = depth.strides[2].intValue
        // Larger is nearer. The scale changes from frame to frame, so only comparisons within one frame count.
        var near = [Float](repeating: 0, count: width * height)
        depth.withUnsafeBytes { bytes in
            let values = bytes.bindMemory(to: Float16.self)
            for y in 0..<height { for x in 0..<width { near[y * width + x] = Float(values[y * stride + x]) } }
        }

        CVPixelBufferLockBaseAddress(mask, [])
        defer { CVPixelBufferUnlockBaseAddress(mask, []) }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: Float16.self) else { return }
        let maskWidth = CVPixelBufferGetWidth(mask), maskHeight = CVPixelBufferGetHeight(mask)
        let maskStride = CVPixelBufferGetBytesPerRow(mask) / MemoryLayout<Float16>.size

        let familiar = matchRoom(input, base, maskWidth, maskHeight, maskStride)

        var person: [Float] = []
        for y in Swift.stride(from: 0, to: height, by: 2) {
            for x in Swift.stride(from: 0, to: width, by: 2) where base[(y * maskHeight / height) * maskStride + x * maskWidth / width] > 0.9 {
                person.append(near[y * width + x])
            }
        }
        guard person.count > width * height / 400 else { return }
        person.sort()
        let own = person[person.count / 2]
        let sample = Swift.stride(from: 0, to: near.count, by: 7).map { near[$0] }.sorted()
        let farthest = sample[sample.count / 20]
        // With nothing much behind the person there is nothing to take out.
        guard own - farthest > own * 0.25 else { return }

        // 1 keeps a pixel, 0 removes it. Distance edges are coarse, so the nearest neighbor decides,
        // which leaves hair and fingers alone.
        var keep = [Float](repeating: 1, count: width * height)
        var removes = false
        for y in 0..<height {
            for x in 0..<width {
                var nearest = -Float.infinity
                for j in max(0, y - 2)...min(height - 1, y + 2) {
                    for i in max(0, x - 2)...min(width - 1, x + 2) { nearest = max(nearest, near[j * width + i]) }
                }
                let value = min(1, max(0, ((nearest - farthest) / (own - farthest) - 0.35) / 0.2))
                keep[y * width + x] = max(value, 1 - familiar[y * width + x])
                if keep[y * width + x] < 1 { removes = true }
            }
        }
        guard removes else { return }

        for y in 0..<maskHeight {
            let v = max(0, min(Float(height - 1), (Float(y) + 0.5) * Float(height) / Float(maskHeight) - 0.5))
            let top = Int(v), bottom = min(height - 1, top + 1), down = v - Float(top)
            for x in 0..<maskWidth where base[y * maskStride + x] > 0.01 {
                let u = max(0, min(Float(width - 1), (Float(x) + 0.5) * Float(width) / Float(maskWidth) - 0.5))
                let left = Int(u), right = min(width - 1, left + 1), across = u - Float(left)
                let upper = keep[top * width + left] * (1 - across) + keep[top * width + right] * across
                let lower = keep[bottom * width + left] * (1 - across) + keep[bottom * width + right] * across
                base[y * maskStride + x] *= Float16(upper * (1 - down) + lower * down)
            }
        }
    }

    /// How much each pixel looks like the room seen there before, from 0 to 1. Also keeps learning the room.
    private func matchRoom(_ frame: CVPixelBuffer, _ mask: UnsafeMutablePointer<Float16>, _ maskWidth: Int, _ maskHeight: Int, _ maskStride: Int) -> [Float] {
        let width = Self.width, height = Self.height
        var match = [Float](repeating: 0, count: width * height)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: UInt8.self) else { return match }
        let stride = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x, pixel = pixels + y * stride + x * 4
                let color = SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
                let known = room[index].x >= 0
                if known {
                    let change = abs(color - room[index]).max()
                    match[index] = 1 - min(1, max(0, (change - 12) / 14))
                }
                // Learn only well away from the person, where the mask is empty all around.
                var covered = false
                for offset in [(0, 0), (-3, 0), (3, 0), (0, -3), (0, 3)] {
                    let column = min(width - 1, max(0, x + offset.0)), row = min(height - 1, max(0, y + offset.1))
                    if mask[(row * maskHeight / height) * maskStride + column * maskWidth / width] > 0.02 { covered = true; break }
                }
                if !covered { room[index] = known ? room[index] + (color - room[index]) * 0.1 : color }
            }
        }
        return match
    }
}
