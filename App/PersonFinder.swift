import CoreML
import CoreVideo
import QuartzCore
import simd

/// Knows what is a person and what is furniture, which the fast matting model does not: it takes a chair
/// behind someone for a part of them. An object detector looks at some of the frames in the background,
/// and its answer corrects the mask of every frame.
///
/// The answer is a little old, so it is moved along with the picture. Where the picture has changed in
/// another way, a pixel is removed if it looks like what was behind the person there before. A hand
/// appearing over the chair does not, and stays.
final class PersonFinder {
    private static let width = 480, height = 264
    private static let gridWidth = 256, gridHeight = 144
    private static let person = 1
    private static let interval = 0.05

    private struct Answer {
        /// How much of each pixel belongs to a person, and the colors it was judged by.
        var person: [Float]
        var colors: [SIMD3<Float>]
        var time: Double
    }

    private let model: MLModel
    private let scaler = FrameScaler(width: PersonFinder.width, height: PersonFinder.height)
    private let queue = DispatchQueue(label: "com.anetrebskii.backdrop.finder", qos: .userInitiated)
    private let lock = NSLock()
    private var answer: Answer?
    private var looking = false
    private var lastLook = 0.0
    /// What was seen where there was no person. Negative where not seen yet.
    private var behind = [SIMD3<Float>](repeating: SIMD3(repeating: -1), count: PersonFinder.gridWidth * PersonFinder.gridHeight)

    init() throws {
        guard let url = Bundle.main.url(forResource: "PersonFinder", withExtension: "mlmodelc") else { throw CocoaError(.fileNoSuchFile) }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Changes `mask` in place. `small` is the copy of the frame the mask was made from.
    func correct(_ mask: CVPixelBuffer, small: CVPixelBuffer) {
        lock.lock()
        let answer = self.answer
        let behind = self.behind
        lock.unlock()
        // An old answer, from before the camera paused, says nothing about this scene.
        guard let answer, CACurrentMediaTime() - answer.time < 0.5 else { return }
        let colors = Self.colors(small)
        let count = Self.gridWidth * Self.gridHeight
        let sources = Self.follow(from: answer, to: colors)
        var keep = [Float](repeating: 1, count: count), fill = [Float](repeating: 0, count: count)
        var change = [Float](repeating: 0, count: count), strange = change
        for index in 0..<count {
            change[index] = abs(colors[index] - answer.colors[sources[index]]).max()
            strange[index] = behind[index].x < 0 ? 255 : abs(colors[index] - behind[index]).max()
        }
        // Judged together with the neighbors: single pixels on patterns and edges differ by chance.
        Self.average(&change)
        Self.average(&strange)
        for index in 0..<count {
            let found = answer.person[sources[index]]
            let same = 1 - Self.ramp(change[index], 12, 26)
            let familiar = 1 - Self.ramp(strange[index], 12, 24)
            keep[index] = same * Self.ramp(found, 0.3, 0.6) + (1 - same) * (1 - familiar)
            // Surely a person, such as dark headphones the matting model is unsure about.
            fill[index] = same * Self.ramp(found, 0.8, 0.95)
        }

        CVPixelBufferLockBaseAddress(mask, [])
        defer { CVPixelBufferUnlockBaseAddress(mask, []) }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: Float16.self) else { return }
        let width = CVPixelBufferGetWidth(mask), height = CVPixelBufferGetHeight(mask)
        let stride = CVPixelBufferGetBytesPerRow(mask) / MemoryLayout<Float16>.size
        Self.dropIslands(&keep) { x, y in Float(base[(y * height / Self.gridHeight) * stride + x * width / Self.gridWidth]) }
        Self.average(&keep)
        keep.withUnsafeBufferPointer { keep in
            fill.withUnsafeBufferPointer { fill in
                for y in 0..<height {
                    let v = max(0, min(Float(Self.gridHeight - 1), (Float(y) + 0.5) * Float(Self.gridHeight) / Float(height) - 0.5))
                    let top = Int(v), down = v - Float(top)
                    let upper = top * Self.gridWidth, lower = min(Self.gridHeight - 1, top + 1) * Self.gridWidth
                    for x in 0..<width {
                        let u = max(0, min(Float(Self.gridWidth - 1), (Float(x) + 0.5) * Float(Self.gridWidth) / Float(width) - 0.5))
                        let left = Int(u), right = min(Self.gridWidth - 1, left + 1), across = u - Float(left)
                        func at(_ map: UnsafeBufferPointer<Float>) -> Float {
                            (map[upper + left] * (1 - across) + map[upper + right] * across) * (1 - down)
                                + (map[lower + left] * (1 - across) + map[lower + right] * across) * down
                        }
                        let value = Float(base[y * stride + x])
                        base[y * stride + x] = Float16(max(value * at(keep), at(fill)))
                    }
                }
            }
        }
    }

    /// Looks at the frame in the background, unless still busy with an earlier one. Call right after the
    /// mask is made, when the Neural Engine is free until the next frame.
    func look(at frame: CVPixelBuffer, small: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        lock.lock()
        let free = !looking && now - lastLook > Self.interval
        if free {
            looking = true
            lastLook = now
        }
        lock.unlock()
        guard free else { return }
        queue.async {
            let found = self.find(in: frame)
            let colors = Self.colors(small)
            self.lock.lock()
            if let found {
                self.answer = Answer(person: found, colors: colors, time: now)
                for index in found.indices where found[index] < 0.1 {
                    let known = self.behind[index]
                    self.behind[index] = known.x < 0 ? colors[index] : known + (colors[index] - known) * 0.4
                }
            } else {
                self.answer = nil
            }
            self.looking = false
            self.lock.unlock()
        }
    }

    /// The share of people in each grid cell, or nothing when nobody is found.
    private func find(in frame: CVPixelBuffer) -> [Float]? {
        guard let scaled = scaler.scaled(frame), let name = model.modelDescription.inputDescriptionsByName.keys.first,
              let input = try? MLMultiArray(shape: [1, 3, Self.height as NSNumber, Self.width as NSNumber], dataType: .float32) else { return nil }
        CVPixelBufferLockBaseAddress(scaled, .readOnly)
        if let pixels = CVPixelBufferGetBaseAddress(scaled)?.assumingMemoryBound(to: UInt8.self) {
            let row = CVPixelBufferGetBytesPerRow(scaled)
            // The colors the detector was trained with.
            let mean: [Float] = [0.485, 0.456, 0.406], spread: [Float] = [0.229, 0.224, 0.225]
            input.withUnsafeMutableBytes { bytes, strides in
                let values = bytes.bindMemory(to: Float.self)
                for channel in 0..<3 {
                    for y in 0..<Self.height {
                        for x in 0..<Self.width {
                            let value = Float(pixels[y * row + x * 4 + 2 - channel]) / 255
                            values[channel * strides[1] + y * strides[2] + x * strides[3]] = (value - mean[channel]) / spread[channel]
                        }
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(scaled, .readOnly)
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [name: MLFeatureValue(multiArray: input)]),
              let result = try? model.prediction(from: provider) else { return nil }
        let outputs = result.featureNames.compactMap { result.featureValue(for: $0)?.multiArrayValue }
        // For each candidate object: a mask, and a score for each class.
        guard let masks = outputs.first(where: { $0.shape.count == 4 }),
              let scores = outputs.first(where: { $0.shape.count == 3 && $0.shape[2].intValue > 4 }) else { return nil }
        let people = (0..<scores.shape[1].intValue).filter { scores[[0, $0 as NSNumber, Self.person as NSNumber]].floatValue > -0.4 }
        guard !people.isEmpty else { return nil }

        let maskHeight = masks.shape[2].intValue, maskWidth = masks.shape[3].intValue
        var best = [Float](repeating: -20, count: maskWidth * maskHeight)
        let strides = masks.strides.map(\.intValue)
        func collect<Value: BinaryFloatingPoint>(_: Value.Type) {
            masks.withUnsafeBytes { bytes in
                let values = bytes.bindMemory(to: Value.self)
                for object in people {
                    for y in 0..<maskHeight {
                        for x in 0..<maskWidth {
                            best[y * maskWidth + x] = max(best[y * maskWidth + x], Float(values[object * strides[1] + y * strides[2] + x * strides[3]]))
                        }
                    }
                }
            }
        }
        if masks.dataType == .float16 { collect(Float16.self) } else { collect(Float.self) }

        var grid = [Float](repeating: 0, count: Self.gridWidth * Self.gridHeight)
        for y in 0..<Self.gridHeight {
            let v = max(0, min(Float(maskHeight - 1), (Float(y) + 0.5) * Float(maskHeight) / Float(Self.gridHeight) - 0.5))
            let top = Int(v) * maskWidth, bottom = min(maskHeight - 1, Int(v) + 1) * maskWidth, down = v - Float(Int(v))
            for x in 0..<Self.gridWidth {
                let u = max(0, min(Float(maskWidth - 1), (Float(x) + 0.5) * Float(maskWidth) / Float(Self.gridWidth) - 0.5))
                let left = Int(u), right = min(maskWidth - 1, left + 1), across = u - Float(left)
                let upper = best[top + left] * (1 - across) + best[top + right] * across
                let lower = best[bottom + left] * (1 - across) + best[bottom + right] * across
                grid[y * Self.gridWidth + x] = 1 / (1 + exp(-(upper * (1 - down) + lower * down)))
            }
        }
        // The detector grows unsure at the very edge of the picture, where people are cut off.
        let rim = 4, width = Self.gridWidth, height = Self.gridHeight
        for y in 0..<height {
            for x in 0..<width where x < rim || y < rim || x >= width - rim || y >= height - rim {
                let inner = min(height - 1 - rim, max(rim, y)) * width + min(width - 1 - rim, max(rim, x))
                grid[y * width + x] = max(grid[y * width + x], grid[inner])
            }
        }
        return grid
    }

    /// For each grid cell, the cell of the earlier frame its content came from.
    private static func follow(from answer: Answer, to colors: [SIMD3<Float>]) -> [Int] {
        let block = 8, reach = 6, width = gridWidth, height = gridHeight
        let columns = width / block, rows = height / block
        let weights = SIMD3<Float>(0.11, 0.59, 0.3)
        let now = colors.map { Int32(($0 * weights).sum()) }, before = answer.colors.map { Int32(($0 * weights).sum()) }
        var moves = [SIMD2<Float>](repeating: .zero, count: columns * rows)
        now.withUnsafeBufferPointer { now in
            before.withUnsafeBufferPointer { before in
                answer.person.withUnsafeBufferPointer { person in
                    for row in 0..<rows {
                        for column in 0..<columns {
                            let left = column * block - 2, top = row * block - 2
                            // Only around people; elsewhere nothing needs to follow.
                            var near = false
                            for y in stride(from: max(0, top - 6), to: min(height, top + 18), by: 4) {
                                for x in stride(from: max(0, left - 6), to: min(width, left + 18), by: 4) where person[y * width + x] > 0.2 { near = true }
                            }
                            guard near else { continue }
                            func cost(_ dx: Int, _ dy: Int) -> Int32 {
                                var sum: Int32 = 0
                                for y in stride(from: top, to: top + 12, by: 2) {
                                    let here = min(height - 1, max(0, y)) * width, there = min(height - 1, max(0, y + dy)) * width
                                    for x in stride(from: left, to: left + 12, by: 2) {
                                        sum &+= abs(now[here + min(width - 1, max(0, x))] &- before[there + min(width - 1, max(0, x + dx))])
                                    }
                                }
                                return sum
                            }
                            let still = cost(0, 0)
                            var best = still, move = SIMD2<Float>.zero
                            if still > 72 {
                                for dy in -reach...reach {
                                    for dx in -reach...reach {
                                        let value = cost(dx, dy) &+ Int32(4 * (abs(dx) + abs(dy)))
                                        if value < best { best = value; move = SIMD2(Float(dx), Float(dy)) }
                                    }
                                }
                            }
                            moves[row * columns + column] = move
                        }
                    }
                }
            }
        }
        var sources = [Int](repeating: 0, count: width * height)
        for y in 0..<height {
            let v = max(0, min(Float(rows - 1), (Float(y) + 0.5) / Float(block) - 0.5)), top = Int(v), bottom = min(rows - 1, top + 1), down = v - Float(top)
            for x in 0..<width {
                let u = max(0, min(Float(columns - 1), (Float(x) + 0.5) / Float(block) - 0.5)), left = Int(u), right = min(columns - 1, left + 1), across = u - Float(left)
                let upper = moves[top * columns + left] * (1 - across) + moves[top * columns + right] * across
                let lower = moves[bottom * columns + left] * (1 - across) + moves[bottom * columns + right] * across
                let move = upper * (1 - down) + lower * down
                sources[y * width + x] = min(height - 1, max(0, y + Int(move.y.rounded()))) * width + min(width - 1, max(0, x + Int(move.x.rounded())))
            }
        }
        return sources
    }

    /// Replaces each cell with the average of the 3x3 cells around it.
    private static func average(_ map: inout [Float]) {
        let width = gridWidth, height = gridHeight
        var rows = map
        for y in 0..<height {
            for x in 1..<width - 1 { rows[y * width + x] = (map[y * width + x - 1] + map[y * width + x] + map[y * width + x + 1]) / 3 }
        }
        for y in 1..<height - 1 {
            for x in 0..<width { map[y * width + x] = (rows[(y - 1) * width + x] + rows[y * width + x] + rows[(y + 1) * width + x]) / 3 }
        }
    }

    /// Clears areas of the corrected mask that are much smaller than the person and not joined to them.
    private static func dropIslands(_ keep: inout [Float], mask: (Int, Int) -> Float) {
        let width = gridWidth, height = gridHeight
        // 0 is empty, 1 is not visited yet, others are numbered areas.
        var area = [Int32](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width where keep[y * width + x] * mask(x, y) > 0.15 { area[y * width + x] = 1 }
        }
        var sizes = [0, 0], stack: [Int] = []
        for start in area.indices where area[start] == 1 {
            let number = Int32(sizes.count)
            var size = 0
            area[start] = number
            stack.append(start)
            while let index = stack.popLast() {
                size += 1
                let x = index % width
                for next in [x > 0 ? index - 1 : -1, x < width - 1 ? index + 1 : -1, index - width, index + width] where next >= 0 && next < area.count && area[next] == 1 {
                    area[next] = number
                    stack.append(next)
                }
            }
            sizes.append(size)
        }
        guard let largest = sizes.max(), largest > 0 else { return }
        for index in area.indices where area[index] > 1 && sizes[Int(area[index])] * 40 < largest { keep[index] = 0 }
    }

    private static func ramp(_ value: Float, _ low: Float, _ high: Float) -> Float {
        min(1, max(0, (value - low) / (high - low)))
    }

    /// The colors of the small frame, averaged over each grid cell.
    private static func colors(_ frame: CVPixelBuffer) -> [SIMD3<Float>] {
        var result = [SIMD3<Float>](repeating: .zero, count: gridWidth * gridHeight)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: UInt8.self) else { return result }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame), row = CVPixelBufferGetBytesPerRow(frame)
        func color(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let pixel = pixels + y * row + x * 4
            return SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
        }
        for y in 0..<gridHeight {
            let top = y * height / gridHeight, bottom = min(height - 1, top + 1)
            for x in 0..<gridWidth {
                let left = x * width / gridWidth, right = min(width - 1, left + 1)
                result[y * gridWidth + x] = (color(left, top) + color(right, top) + color(left, bottom) + color(right, bottom)) / 4
            }
        }
        return result
    }
}
