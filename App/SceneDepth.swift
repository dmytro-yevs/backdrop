import CoreML
import CoreVideo
import QuartzCore
import simd

/// Takes things behind the person out of their mask, such as a coat on the wall that touches their
/// outline. A thing goes only if it is far away and looks like the background seen there before, so a
/// raised hand stays even when its distance is misjudged.
///
/// Distances are estimated a few times a second between frames: the things to remove stand still, and
/// the comparison with the room is made for every frame.
final class SceneDepth {
    private static let width = 280, height = 168
    private static let interval = 0.2

    private let model: MLModel
    private let scaler = FrameScaler(width: SceneDepth.width, height: SceneDepth.height)
    private let queue = DispatchQueue(label: "com.anetrebskii.backdrop.depth", qos: .userInitiated)
    private let lock = NSLock()
    /// 1 where things are near, 0 where they are far. Empty until the first estimate.
    private var near: [Float] = []
    private var studying = false
    private var lastStudy = 0.0
    /// The room without the person, learned where the mask is empty. Negative where not seen yet.
    private var room = [SIMD3<Float>](repeating: SIMD3(repeating: -1), count: SceneDepth.width * SceneDepth.height)
    private var covered = [Bool](repeating: false, count: SceneDepth.width * SceneDepth.height)
    private var keep = [Float](repeating: 1, count: SceneDepth.width * SceneDepth.height)

    init() throws {
        guard let url = Bundle.main.url(forResource: "SceneDepth", withExtension: "mlmodelc") else { throw CocoaError(.fileNoSuchFile) }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Changes `mask` in place. `frame` is the small copy of the frame the mask was made from.
    func removeFar(from mask: CVPixelBuffer, frame: CVPixelBuffer) {
        lock.lock()
        let near = self.near
        lock.unlock()
        let width = Self.width, height = Self.height
        CVPixelBufferLockBaseAddress(mask, [])
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(mask, [])
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: Float16.self),
              let pixels = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: UInt8.self) else { return }
        let maskWidth = CVPixelBufferGetWidth(mask), maskHeight = CVPixelBufferGetHeight(mask)
        let maskStride = CVPixelBufferGetBytesPerRow(mask) / MemoryLayout<Float16>.size
        let frameWidth = CVPixelBufferGetWidth(frame), frameHeight = CVPixelBufferGetHeight(frame), frameStride = CVPixelBufferGetBytesPerRow(frame)

        var removes = false
        covered.withUnsafeMutableBufferPointer { covered in
            room.withUnsafeMutableBufferPointer { room in
                keep.withUnsafeMutableBufferPointer { keep in
                    for y in 0..<height {
                        let row = base + (y * maskHeight / height) * maskStride
                        for x in 0..<width { covered[y * width + x] = row[x * maskWidth / width] > 0.02 }
                    }
                    for y in 0..<height {
                        let row = pixels + (y * frameHeight / height) * frameStride
                        let above = max(0, y - 3) * width, below = min(height - 1, y + 3) * width
                        for x in 0..<width {
                            let index = y * width + x, pixel = row + (x * frameWidth / width) * 4
                            let color = SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
                            let known = room[index].x >= 0
                            keep[index] = 1
                            if covered[index], known, !near.isEmpty, near[index] < 1 {
                                let change = abs(color - room[index]).max()
                                keep[index] = max(near[index], min(1, max(0, (change - 12) / 14)))
                                if keep[index] < 1 { removes = true }
                            }
                            // Learn only well away from the person, where the mask is empty all around.
                            if !covered[index], !covered[above + x], !covered[below + x], !covered[y * width + max(0, x - 3)], !covered[y * width + min(width - 1, x + 3)] {
                                room[index] = known ? room[index] + (color - room[index]) * 0.1 : color
                            }
                        }
                    }
                }
            }
        }
        guard removes else { return }
        keep.withUnsafeBufferPointer { keep in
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
    }

    /// Estimates distances in the background, if it is time to. Call after a frame is sent, so that the
    /// Neural Engine is free again before the next one.
    func study(_ frame: CVPixelBuffer, mask: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        lock.lock()
        let due = !studying && now - lastStudy > Self.interval
        if due { studying = true; lastStudy = now }
        lock.unlock()
        guard due else { return }
        queue.async {
            let result = self.estimate(frame, mask)
            self.lock.lock()
            if let result { self.near = result }
            self.studying = false
            self.lock.unlock()
        }
    }

    /// Nothing when the distances are unclear.
    private func estimate(_ frame: CVPixelBuffer, _ mask: CVPixelBuffer) -> [Float]? {
        guard let input = scaler.scaled(frame),
              let provider = try? MLDictionaryFeatureProvider(dictionary: ["src": MLFeatureValue(pixelBuffer: input)]),
              let depth = try? model.prediction(from: provider).featureValue(for: "depth")?.multiArrayValue else { return nil }
        let width = Self.width, height = Self.height
        let stride = depth.strides[2].intValue
        // Larger is nearer. The scale changes from frame to frame, so only comparisons within one frame count.
        var values = [Float](repeating: 0, count: width * height)
        depth.withUnsafeBytes { bytes in
            let source = bytes.bindMemory(to: Float16.self)
            for y in 0..<height { for x in 0..<width { values[y * width + x] = Float(source[y * stride + x]) } }
        }
        var person: [Float] = []
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: Float16.self) {
            let maskWidth = CVPixelBufferGetWidth(mask), maskHeight = CVPixelBufferGetHeight(mask)
            let maskStride = CVPixelBufferGetBytesPerRow(mask) / MemoryLayout<Float16>.size
            for y in Swift.stride(from: 0, to: height, by: 2) {
                for x in Swift.stride(from: 0, to: width, by: 2) where base[(y * maskHeight / height) * maskStride + x * maskWidth / width] > 0.9 {
                    person.append(values[y * width + x])
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, .readOnly)
        guard person.count > width * height / 400 else { return nil }
        person.sort()
        let own = person[person.count / 2]
        let sample = Swift.stride(from: 0, to: values.count, by: 7).map { values[$0] }.sorted()
        let farthest = sample[sample.count / 20]
        // With nothing much behind the person there is nothing to take out.
        guard own - farthest > own * 0.25 else { return nil }

        // Distance edges are coarse, so the nearest neighbor decides, which leaves hair and fingers alone.
        var result = [Float](repeating: 1, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var nearest = -Float.infinity
                for j in max(0, y - 2)...min(height - 1, y + 2) {
                    for i in max(0, x - 2)...min(width - 1, x + 2) { nearest = max(nearest, values[j * width + i]) }
                }
                result[y * width + x] = min(1, max(0, ((nearest - farthest) / (own - farthest) - 0.35) / 0.2))
            }
        }
        return result
    }
}
