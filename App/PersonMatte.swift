import CoreML
import CoreVideo
import QuartzCore

enum MatteQuality: String, CaseIterable, Identifiable {
    case personal, best, fast
    var id: Self { self }

    var title: String {
        switch self {
        case .personal: "My room"
        case .best: "Best"
        case .fast: "Fast"
        }
    }

    var model: URL? {
        switch self {
        case .personal: Self.personalModel
        case .best: Bundle.main.url(forResource: "PersonMatte", withExtension: "mlmodelc")
        case .fast: Bundle.main.url(forResource: "PersonMatteFast", withExtension: "mlmodelc")
        }
    }

    /// A model trained on this user in their room. It stays on this Mac and is not part of the app.
    private static let personalModel = MediaFolder.base.appendingPathComponent("PersonMatte.mlmodelc")
    static let available = FileManager.default.fileExists(atPath: personalModel.path) ? allCases : [.best, .fast]
}

/// Finds the person in each frame with a recurrent matting model. The model remembers earlier frames,
/// so objects near the person do not jump in and out of the mask. Not thread-safe.
final class PersonMatte {
    private static let width = 512, height = 288
    private static let states = ["r1", "r2", "r3", "r4"]

    private let model: MLModel
    private let blank: [String: MLFeatureValue]
    private var memory: [String: MLFeatureValue]
    private var lastTime = 0.0
    private let scaler = FrameScaler(width: PersonMatte.width, height: PersonMatte.height)
    private let masks = FrameScaler.pool(width: PersonMatte.width, height: PersonMatte.height, format: kCVPixelFormatType_OneComponent16Half)

    init(_ quality: MatteQuality) throws {
        guard let url = quality.model else { throw CocoaError(.fileNoSuchFile) }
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
    }

    /// The share of the person in each pixel, from 0 to 1, covering the whole frame, and the small copy
    /// of the frame it was made from.
    func mask(for frame: CVPixelBuffer) -> (mask: CVPixelBuffer, small: CVPixelBuffer)? {
        let now = CACurrentMediaTime()
        // After a pause the scene may be a different one.
        if now - lastTime > 0.5 { memory = blank }
        lastTime = now
        guard let input = scaler.scaled(frame), let mask = FrameScaler.buffer(from: masks) else { return nil }
        let options = MLPredictionOptions()
        options.outputBackings = ["pha": MLMultiArray(pixelBuffer: mask, shape: [1, 1, Self.height as NSNumber, Self.width as NSNumber])]
        var features = memory
        features["src"] = MLFeatureValue(pixelBuffer: input)
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: features),
              let result = try? model.prediction(from: provider, options: options) else { return nil }
        for state in Self.states { memory[state + "i"] = result.featureValue(for: state + "o") }
        return (mask, input)
    }
}
