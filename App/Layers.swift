import AppKit

/// A picture or video placed behind or in front of the person.
struct Layer: Codable, Identifiable, Equatable {
    var id = UUID()
    var file: URL
    var inFront = true
    var visible = true
    /// Center of the layer, from the top left corner, as a share of the picture.
    var x = 0.8
    var y = 0.25
    /// Width as a share of the picture's width.
    var size = 0.3
    var opacity = 1.0
}

/// The layers, the first one at the back. Every change is saved.
final class LayerStack: ObservableObject {
    @Published var layers: [Layer] = [] { didSet { if layers != oldValue { save() } } }
    @Published var selected: UUID?
    @Published private(set) var thumbnails: [UUID: CGImage] = [:]
    var onChange: ((LayerStack) -> Void)?

    private var media: [UUID: Media] = [:]
    private let folder: MediaFolder
    private var playing = false

    init(folder: MediaFolder = MediaFolder("Layers")) {
        self.folder = folder
        let saved = UserDefaults.standard.data(forKey: "layers").flatMap { try? JSONDecoder().decode([Layer].self, from: $0) } ?? []
        layers = saved.filter { FileManager.default.fileExists(atPath: $0.file.path) }
        layers.forEach(open)
    }

    func add(_ source: URL) {
        guard let file = folder.add(source) else { return }
        let layer = Layer(file: file)
        open(layer)
        guard media[layer.id] != nil else { return }
        layers.append(layer)
        selected = layer.id
    }

    func remove(_ layer: Layer) {
        media[layer.id] = nil
        thumbnails[layer.id] = nil
        if selected == layer.id { selected = nil }
        layers.removeAll { $0.id == layer.id }
        NSWorkspace.shared.recycle([layer.file])
    }

    /// Moves a layer by `offset` places towards the front.
    func move(_ layer: Layer, by offset: Int) {
        guard let index = layers.firstIndex(where: { $0.id == layer.id }), layers.indices.contains(index + offset) else { return }
        layers.swapAt(index, index + offset)
    }

    func setPlaying(_ playing: Bool) {
        self.playing = playing
        media.values.forEach { $0.setPlaying(playing) }
    }

    var visible: [(layer: Layer, media: Media)] {
        layers.compactMap { layer in layer.visible ? media[layer.id].map { (layer, $0) } : nil }
    }

    private func open(_ layer: Layer) {
        media[layer.id] = MediaFile.open(layer.file)
        media[layer.id]?.setPlaying(playing)
        Task { @MainActor in thumbnails[layer.id] = await MediaFile.thumbnail(for: layer.file) }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(layers), forKey: "layers")
        onChange?(self)
    }
}
