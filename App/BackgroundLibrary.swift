import AppKit

/// A folder where Backdrop keeps its own copies of chosen files.
struct MediaFolder {
    private static let base = ProcessInfo.processInfo.environment["BACKDROP_LIBRARY"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Backdrop")

    let url: URL

    init(_ name: String) {
        url = Self.base.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func add(_ source: URL) -> URL? {
        var target = url.appendingPathComponent(source.lastPathComponent)
        var counter = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = url.appendingPathComponent("\(source.deletingPathExtension().lastPathComponent) \(counter).\(source.pathExtension)")
            counter += 1
        }
        return (try? FileManager.default.copyItem(at: source, to: target)) != nil ? target : nil
    }
}

struct BackgroundItem: Identifiable, Equatable {
    let url: URL
    let thumbnail: CGImage?
    var id: URL { url }
}

final class BackgroundLibrary: ObservableObject {
    @Published private(set) var items: [BackgroundItem] = []

    private let folder = MediaFolder("Backgrounds")

    init() { reload() }

    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)) ?? []
        let files = urls.filter(MediaFile.isSupported).sorted { creationDate($0) < creationDate($1) }
        Task { @MainActor in
            var loaded: [BackgroundItem] = []
            for file in files { loaded.append(BackgroundItem(url: file, thumbnail: await MediaFile.thumbnail(for: file))) }
            items = loaded
        }
    }

    func add(_ source: URL) -> URL? {
        let target = folder.add(source)
        if target != nil { reload() }
        return target
    }

    func remove(_ item: BackgroundItem) {
        NSWorkspace.shared.recycle([item.url]) { _, _ in
            DispatchQueue.main.async { self.reload() }
        }
    }

    private func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
}
