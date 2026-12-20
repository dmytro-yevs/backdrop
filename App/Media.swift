import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// A picture, an animated picture or a looping silent video.
protocol Media: AnyObject {
    /// The picture to show now. Safe to call from any thread.
    var current: CVPixelBuffer? { get }
    func setPlaying(_ playing: Bool)
}

enum MediaFile {
    static let contentTypes: [UTType] = [.image, .movie]

    static func isSupported(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    static func open(_ url: URL) -> Media? {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true ? Video(url) : Picture(url)
    }

    static func thumbnail(for url: URL) async -> CGImage? {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            return try? await generator.image(at: .zero).image
        }
        return CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { Picture.decode($0, 0, maxSize: 240) }
    }
}

private final class Picture: Media {
    private let source: CGImageSource
    /// When each frame ends, in seconds from the start. Empty for a still picture.
    private var ends: [Double] = []
    private let queue = DispatchQueue(label: "com.anetrebskii.backdrop.picture", qos: .userInitiated)
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var requested = 0
    private var playing = true

    init?(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let first = Self.decode(source, 0, maxSize: 1920) else { return nil }
        self.source = source
        buffer = Self.pixels(first)
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return }
        let delays = (0..<count).map { Self.delay(source, $0) }
        // Several pictures without timing, as in some HEIC files, are not an animation.
        guard delays.contains(where: { $0 != nil }) else { return }
        var end = 0.0
        ends = delays.map { end += $0 ?? 0.1; return end }
    }

    var current: CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard playing, let length = ends.last else { return buffer }
        let time = CACurrentMediaTime().truncatingRemainder(dividingBy: length)
        let index = ends.firstIndex { time < $0 } ?? 0
        if index != requested {
            requested = index
            queue.async { [weak self] in self?.show(index) }
        }
        return buffer
    }

    func setPlaying(_ playing: Bool) {
        lock.lock()
        self.playing = playing
        lock.unlock()
    }

    private func show(_ index: Int) {
        lock.lock()
        let outdated = index != requested
        lock.unlock()
        guard !outdated, let image = Self.decode(source, index, maxSize: 1920), let next = Self.pixels(image) else { return }
        lock.lock()
        buffer = next
        lock.unlock()
    }

    static func decode(_ source: CGImageSource, _ index: Int, maxSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    /// GIF, APNG and WebP keep the delay under the same names, each in its own dictionary.
    private static func delay(_ source: CGImageSource, _ index: Int) -> Double? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
        for case let format as [String: Any] in properties.values {
            let delay = format["UnclampedDelayTime"] as? Double ?? 0
            if let value = delay > 0 ? delay : format["DelayTime"] as? Double { return value < 0.02 ? 0.1 : value }
        }
        return nil
    }

    private static func pixels(_ image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.clear(area)
        context.draw(image, in: area)
        return buffer
    }
}

private final class Video: Media {
    private let player: AVPlayer
    private let output: AVPlayerItemVideoOutput
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var observer: NSObjectProtocol?

    init(_ url: URL) {
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        let item = AVPlayerItem(url: url)
        item.add(output)
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.preventsDisplaySleepDuringVideoPlayback = false
        observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil) { [weak player] _ in
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        player.pause()
    }

    var current: CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: time), let next = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) { buffer = next }
        return buffer
    }

    func setPlaying(_ playing: Bool) {
        if playing { player.play() } else { player.pause() }
    }
}
