import CoreML
import CoreVideo
import QuartzCore
import VideoToolbox

/// Finds the person in each frame with a recurrent matting model. The model remembers earlier frames,
/// so objects near the person do not jump in and out of the mask. Not thread-safe.
final class PersonMatte {
    private static let width = 512, height = 288
    private static let states = ["r1", "r2", "r3", "r4"]

    private let model: MLModel
    private let blank: [String: MLFeatureValue]
    private var memory: [String: MLFeatureValue]
    private var lastTime = 0.0
    private var scaler: VTPixelTransferSession?
    private let inputs: CVPixelBufferPool
    private let masks: CVPixelBufferPool

    init() throws {
        guard let url = Bundle.main.url(forResource: "PersonMatte", withExtension: "mlmodelc") else { throw CocoaError(.fileNoSuchFile) }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: url, configuration: configuration)
        var blank: [String: MLFeatureValue] = [:]
        for state in Self.states {
            guard let shape = model.modelDescription.inputDescriptionsByName[state + "i"]?.multiArrayConstraint?.shape else { throw CocoaError(.featureUnsupported) }
            let array = try MLMultiArray(shape: shape, dataType: .float16)
            array.withUnsafeMutableBytes { bytes, _ in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
            blank[state + "i"] = MLFeatureValue(multiArray: array)
        }
        self.blank = blank
        memory = blank
        inputs = Self.pool(kCVPixelFormatType_32BGRA)
        masks = Self.pool(kCVPixelFormatType_OneComponent16Half)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
    }

    /// The share of the person in each pixel, from 0 to 1, covering the whole frame.
    func mask(for frame: CVPixelBuffer) -> CVPixelBuffer? {
        let now = CACurrentMediaTime()
        // After a pause the scene may be a different one.
        if now - lastTime > 0.5 { memory = blank }
        lastTime = now
        guard let scaler, let input = Self.buffer(from: inputs), let mask = Self.buffer(from: masks),
              VTPixelTransferSessionTransferImage(scaler, from: frame, to: input) == noErr else { return nil }
        let options = MLPredictionOptions()
        options.outputBackings = ["pha": MLMultiArray(pixelBuffer: mask, shape: [1, 1, Self.height as NSNumber, Self.width as NSNumber])]
        var features = memory
        features["src"] = MLFeatureValue(pixelBuffer: input)
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: features),
              let result = try? model.prediction(from: provider, options: options) else { return nil }
        for state in Self.states { memory[state + "i"] = result.featureValue(for: state + "o") }
        return mask
    }

    private static func pool(_ format: OSType) -> CVPixelBufferPool {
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

    private static func buffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}
