import AppKit
import AVFoundation
import CoreImage
import Metal
import Vision

enum BackgroundStyle: String, CaseIterable, Identifiable {
    case blur, image
    var id: Self { self }
    var title: String { self == .blur ? "Blur" : "Image" }
}

enum SegmentationQuality: String, CaseIterable, Identifiable {
    case fast, balanced, accurate
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var level: VNGeneratePersonSegmentationRequest.QualityLevel {
        switch self {
        case .fast: .fast
        case .balanced: .balanced
        case .accurate: .accurate
        }
    }
}

enum CameraState: Equatable {
    case starting, running, noCamera, denied
}

/// The person mask of one frame. `buffer` is valid once `ready` is done.
private final class PersonMask {
    let ready = DispatchGroup()
    let arrived: CFTimeInterval
    var buffer: CVPixelBuffer?

    init(arrived: CFTimeInterval) { self.arrived = arrived }
}

/// Segments one frame at a time on its own queue, so several frames can be in flight.
private final class Segmenter {
    private let request = VNGeneratePersonSegmentationRequest()
    private let handler = VNSequenceRequestHandler()
    private let queue = DispatchQueue(label: "com.anetrebskii.backdrop.segmentation", qos: .userInteractive)
    private let lock = NSLock()
    private var pending = 0

    init() { request.outputPixelFormat = kCVPixelFormatType_OneComponent8 }

    var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending == 0
    }

    func segment(_ pixelBuffer: CVPixelBuffer, arrived: CFTimeInterval, level: VNGeneratePersonSegmentationRequest.QualityLevel, completion: @escaping (PersonMask) -> Void) -> PersonMask {
        let mask = PersonMask(arrived: arrived)
        mask.ready.enter()
        lock.lock()
        pending += 1
        lock.unlock()
        queue.async {
            self.request.qualityLevel = level
            if (try? self.handler.perform([self.request], on: pixelBuffer)) != nil {
                mask.buffer = self.request.results?.first?.pixelBuffer
            }
            self.lock.lock()
            self.pending -= 1
            self.lock.unlock()
            if mask.buffer != nil { completion(mask) }
            mask.ready.leave()
        }
        return mask
    }
}

private struct RenderSettings {
    var effectOn = true
    var style: BackgroundStyle = .blur
    var quality: SegmentationQuality = .balanced
    var softness = 1.0
    var blurStrength = 0.5
    var background: CVPixelBuffer?
    var size = Pipeline.size720
    var maskInterval = 1
    var lowDelay = true
}

final class Pipeline: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let size1080 = CGSize(width: 1920, height: 1080)
    static let size720 = CGSize(width: 1280, height: 720)
    private var outputSize = Pipeline.size720

    @Published var cameras: [AVCaptureDevice] = []
    @Published var cameraID = "" { didSet { if cameraID != oldValue { configureSession() } } }
    @Published var effectOn: Bool { didSet { defaults.set(effectOn, forKey: "effectOn"); pushSettings() } }
    @Published var style: BackgroundStyle { didSet { defaults.set(style.rawValue, forKey: "style"); pushSettings() } }
    @Published var quality: SegmentationQuality { didSet { defaults.set(quality.rawValue, forKey: "quality"); pushSettings() } }
    @Published var softness: Double { didSet { defaults.set(softness, forKey: "softness"); pushSettings() } }
    @Published var blurStrength: Double { didSet { defaults.set(blurStrength, forKey: "blurStrength"); pushSettings() } }
    @Published var backgroundURL: URL? { didSet { defaults.set(backgroundURL?.path, forKey: "background"); loadBackground() } }
    @Published var frameRate: Int { didSet { defaults.set(frameRate, forKey: "frameRate"); lock.lock(); frameInterval = 1 / Double(frameRate); lock.unlock() } }
    @Published var maskInterval: Int { didSet { defaults.set(maskInterval, forKey: "maskInterval"); pushSettings() } }
    @Published var lowDelay: Bool { didSet { defaults.set(lowDelay, forKey: "lowDelay"); pushSettings() } }
    @Published var imageBlur: Double { didSet { defaults.set(imageBlur, forKey: "imageBlur"); blurBackground() } }
    @Published var preview: CGImage?
    @Published var stats = ""
    @Published var cameraState: CameraState = .starting
    @Published var virtualCameraConnected = false
    @Published var panelVisible = false { didSet { lock.lock(); previewWanted = panelVisible; lock.unlock(); updateCapture() } }
    @Published var systemBackgroundOn = false
    private var viewerActive = false
    private var wantsCapture = false
    private let sessionQueue = DispatchQueue(label: "com.anetrebskii.backdrop.session")

    private let defaults = UserDefaults.standard
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "com.anetrebskii.backdrop.video", qos: .userInteractive)
    private let compositor = try! Compositor(device: MTLCreateSystemDefaultDevice()!)
    private let ciContext = CIContext(mtlDevice: MTLCreateSystemDefaultDevice()!, options: [.cacheIntermediates: false])
    // Balanced segmentation alone takes most of a 30 fps frame. Overlapping two frames keeps the
    // full rate while every frame gets its own mask. Beyond two, frames are dropped, not queued.
    private static let framesInFlight = 2
    private let segmenters = (0..<Pipeline.framesInFlight).map { _ in Segmenter() }
    private let slots = DispatchSemaphore(value: Pipeline.framesInFlight)
    private let renderQueue = DispatchQueue(label: "com.anetrebskii.backdrop.render", qos: .userInteractive)
    private var captured = 0
    private var latestMask: PersonMask?
    private var finishedMask: PersonMask?
    private let sink = VirtualCameraSink()
    private let lock = NSLock()
    private var settings = RenderSettings()
    private var sourceBackground: CIImage?
    private var backgroundImage: CVPixelBuffer?
    private var outputPool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var reconnectTimer: Timer?
    private var fixtureTimer: DispatchSourceTimer?
    private var started = false
    private var frames = 0
    private var delay = 0.0
    private var lastMask: CVPixelBuffer?
    private var previewWanted = false
    private var frameInterval = 1.0 / 30
    private var nextFrameTime = 0.0
    private var statsStart = CACurrentMediaTime()
    private(set) var lastOutput: CVPixelBuffer?

    override init() {
        effectOn = defaults.object(forKey: "effectOn") as? Bool ?? true
        style = BackgroundStyle(rawValue: defaults.string(forKey: "style") ?? "") ?? .blur
        quality = SegmentationQuality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .balanced
        softness = defaults.object(forKey: "softness") as? Double ?? 1.0
        blurStrength = defaults.object(forKey: "blurStrength") as? Double ?? 0.5
        imageBlur = defaults.object(forKey: "imageBlur") as? Double ?? 0
        maskInterval = defaults.object(forKey: "maskInterval") as? Int ?? 1
        lowDelay = defaults.object(forKey: "lowDelay") as? Bool ?? true
        let rate = defaults.object(forKey: "frameRate") as? Int ?? 30
        frameRate = rate
        frameInterval = 1 / Double(rate)
        backgroundURL = defaults.string(forKey: "background").map { URL(fileURLWithPath: $0) }
        super.init()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)
        loadBackground()
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in self?.refreshCameras() }
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] _ in self?.refreshCameras() }
    }

    func start() {
        guard !started else { return }
        started = true
        if let fixture = ProcessInfo.processInfo.environment["BACKDROP_FIXTURE"] {
            virtualCameraConnected = true
            startFixture(path: fixture)
            return
        }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.connectVirtualCamera() }
        connectVirtualCamera()
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async {
                if granted {
                    self.refreshCameras()
                } else {
                    self.cameraState = .denied
                }
            }
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }

    private let sinkQueue = DispatchQueue(label: "com.anetrebskii.backdrop.sink")

    func connectVirtualCamera() {
        sinkQueue.async {
            let connected = self.sink.connect()
            let width = connected ? self.sink.viewerWidth() : 0
            let viewer = width > 0
            DispatchQueue.main.async {
                self.setOutputSize(width == Int(Self.size1080.width) ? Self.size1080 : Self.size720)
                if self.virtualCameraConnected != connected { self.virtualCameraConnected = connected }
                if #available(macOS 15.0, *), self.fixtureTimer == nil, self.systemBackgroundOn != AVCaptureDevice.isBackgroundReplacementEnabled {
                    self.systemBackgroundOn = AVCaptureDevice.isBackgroundReplacementEnabled
                }
                if self.viewerActive != viewer {
                    self.viewerActive = viewer
                    self.updateCapture()
                }
            }
        }
    }

    private func setOutputSize(_ size: CGSize) {
        guard size != outputSize else { return }
        outputSize = size
        blurBackground()
        sessionQueue.async {
            guard !self.session.inputs.isEmpty else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = self.preset(for: size)
            self.session.commitConfiguration()
        }
    }

    private func preset(for size: CGSize) -> AVCaptureSession.Preset {
        let wanted: AVCaptureSession.Preset = size == Self.size1080 ? .hd1920x1080 : .hd1280x720
        return session.canSetSessionPreset(wanted) ? wanted : .high
    }

    private func updateCapture() {
        let want = panelVisible || viewerActive
        guard want != wantsCapture, fixtureTimer == nil else { return }
        wantsCapture = want
        sessionQueue.async {
            if want, !self.session.inputs.isEmpty, !self.session.isRunning {
                self.session.startRunning()
            } else if !want, self.session.isRunning {
                self.session.stopRunning()
            }
        }
        if !want { stats = "" }
    }

    func refreshCameras() {
        guard fixtureTimer == nil else { return }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.continuityCamera, .builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
        cameras = discovery.devices.filter { $0.localizedName != VirtualCameraSink.deviceName && !$0.localizedName.localizedCaseInsensitiveContains("virtual") }
        if !cameras.contains(where: { $0.uniqueID == cameraID }) {
            let saved = defaults.string(forKey: "camera")
            cameraID = (cameras.first { $0.uniqueID == saved } ?? cameras.first { $0.deviceType == .continuityCamera } ?? cameras.first { $0.localizedName.hasPrefix("iPhone") } ?? cameras.first)?.uniqueID ?? ""
        }
        if cameras.isEmpty {
            cameraState = .noCamera
            preview = nil
        }
    }

    private func startFixture(path: String) {
        guard let image = CIImage(contentsOf: URL(fileURLWithPath: path)) else {
            cameraState = .noCamera
            return
        }
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(image.extent.width), Int(image.extent.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
        guard let buffer else { return }
        ciContext.render(image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)), to: buffer)
        cameraState = .running
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in
            self?.enqueue(buffer, time: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        timer.resume()
        fixtureTimer = timer
    }

    private func configureSession() {
        defaults.set(cameraID, forKey: "camera")
        let device = cameras.first { $0.uniqueID == cameraID }
        cameraState = device == nil ? .noCamera : .starting
        let want = wantsCapture
        let size = outputSize
        sessionQueue.async {
            self.session.beginConfiguration()
            self.session.inputs.forEach { self.session.removeInput($0) }
            if self.session.outputs.isEmpty, self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
            var ok = false
            if let device, let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input) {
                self.session.addInput(input)
                self.session.sessionPreset = self.preset(for: size)
                ok = true
            }
            self.session.commitConfiguration()
            if ok, want, !self.session.isRunning { self.session.startRunning() }
            if !ok {
                DispatchQueue.main.async { self.cameraState = .noCamera }
            }
        }
    }

    private func loadBackground() {
        sourceBackground = backgroundURL.flatMap { CIImage(contentsOf: $0, options: [.applyOrientationProperty: true]) }
        blurBackground()
    }

    private func blurBackground() {
        let rect = CGRect(origin: .zero, size: outputSize)
        backgroundImage = nil
        if let source = sourceBackground {
            var image = source.transformed(by: Self.fillTransform(from: source.extent, to: outputSize)).cropped(to: rect)
            if imageBlur > 0 {
                image = image.clampedToExtent().applyingGaussianBlur(sigma: imageBlur * 40 * outputSize.width / 1920).cropped(to: rect)
            }
            var buffer: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferCreate(kCFAllocatorDefault, Int(rect.width), Int(rect.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
            if let buffer {
                let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
                ciContext.render(image, to: buffer, bounds: rect, colorSpace: sRGB)
                backgroundImage = buffer
            }
        }
        pushSettings()
    }

    private func pushSettings() {
        let next = RenderSettings(effectOn: effectOn, style: style, quality: quality, softness: softness, blurStrength: blurStrength, background: backgroundImage, size: outputSize, maskInterval: maskInterval, lowDelay: lowDelay)
        lock.lock()
        settings = next
        lock.unlock()
    }

    private static func fillTransform(from extent: CGRect, to size: CGSize) -> CGAffineTransform {
        let scale = max(size.width / extent.width, size.height / extent.height)
        let tx = (size.width - extent.width * scale) / 2 - extent.minX * scale
        let ty = (size.height - extent.height * scale) / 2 - extent.minY * scale
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = time.seconds
        lock.lock()
        let interval = frameInterval
        lock.unlock()
        if seconds + 0.008 < nextFrameTime { return }
        nextFrameTime = max(nextFrameTime + interval, seconds)
        enqueue(pixelBuffer, time: time)
    }

    /// Starts segmentation and queues the render in capture order. Called on `videoQueue`.
    func enqueue(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        let arrived = CACurrentMediaTime()
        guard slots.wait(timeout: .now()) == .success else { return }
        lock.lock()
        let current = settings
        let wantPreview = previewWanted
        lock.unlock()

        var mask: PersonMask?
        if current.effectOn {
            let due = captured % current.maskInterval == 0 || !isFresh(latestMask, at: arrived)
            // A busy segmenter is only used when there is no mask at all to fall back on.
            if due, let segmenter = segmenters.first(where: \.isIdle) ?? (isFresh(latestMask, at: arrived) ? nil : segmenters[0]) {
                latestMask = segmenter.segment(pixelBuffer, arrived: arrived, level: current.quality.level) { [weak self] in self?.finished($0) }
            }
            lock.lock()
            let ready = finishedMask
            lock.unlock()
            mask = current.lowDelay && isFresh(ready, at: arrived) ? ready : latestMask
        }
        captured += 1
        renderQueue.async {
            mask?.ready.wait()
            self.process(pixelBuffer, mask: mask?.buffer, settings: current, time: time, arrived: arrived, wantPreview: wantPreview)
            self.slots.signal()
        }
    }

    private func finished(_ mask: PersonMask) {
        lock.lock()
        if mask.arrived > finishedMask?.arrived ?? 0 { finishedMask = mask }
        lock.unlock()
    }

    /// An old mask, for example from before the camera paused, would uncover the background.
    private func isFresh(_ mask: PersonMask?, at time: CFTimeInterval) -> Bool {
        guard let mask else { return false }
        return time - mask.arrived < 0.3
    }

    private func process(_ pixelBuffer: CVPixelBuffer, mask: CVPixelBuffer?, settings current: RenderSettings, time: CMTime, arrived: CFTimeInterval, wantPreview: Bool) {

        if poolSize != current.size {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(current.size.width),
                kCVPixelBufferHeightKey as String: Int(current.size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            outputPool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &outputPool)
            poolSize = current.size
        }
        guard let outputPool else { return }
        var outputBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, outputPool, &outputBuffer) == kCVReturnSuccess, let outputBuffer else { return }

        if let mask { lastMask = mask }
        if current.effectOn, let maskBuffer = lastMask {
            let scale = Float(current.size.width / 1920)
            var softness = Float(current.softness) * scale
            if current.quality == .fast {
                // Hides the coarse pixels of the fast mask.
                softness = max(softness, Float(current.size.width) / Float(CVPixelBufferGetWidth(maskBuffer)))
            }
            let background: Compositor.Background
            if current.style == .image, let image = current.background, CVPixelBufferGetWidth(image) == Int(current.size.width) {
                background = .image(image)
            } else {
                background = .blur(radius: Float(16 + current.blurStrength * 80) * scale)
            }
            guard compositor.render(frame: pixelBuffer, mask: maskBuffer, background: background, softness: softness, to: outputBuffer) else { return }
        } else {
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            let frame = source.transformed(by: Self.fillTransform(from: source.extent, to: current.size))
            ciContext.render(frame, to: outputBuffer, bounds: CGRect(origin: .zero, size: current.size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        sink.send(outputBuffer, presentationTime: time)
        lastOutput = outputBuffer

        frames += 1
        delay += CACurrentMediaTime() - arrived
        if frames % 2 == 0, wantPreview {
            let small = CIImage(cvPixelBuffer: outputBuffer).transformed(by: CGAffineTransform(scaleX: 640 / current.size.width, y: 640 / current.size.width))
            if let image = ciContext.createCGImage(small, from: small.extent) {
                DispatchQueue.main.async {
                    self.preview = image
                    if self.cameraState != .running { self.cameraState = .running }
                }
            }
        }
        let elapsed = CACurrentMediaTime() - statsStart
        if elapsed >= 1 {
            let fps = Double(frames) / elapsed
            let ms = delay / Double(frames) * 1000
            frames = 0
            delay = 0
            statsStart = CACurrentMediaTime()
            let text = String(format: "%.0f fps, %.0f ms", fps, ms)
            DispatchQueue.main.async { self.stats = text }
        }
    }

    func stopForSnapshot(state: CameraState) {
        fixtureTimer?.cancel()
        videoQueue.sync {}
        renderQueue.sync {}
        DispatchQueue.main.async {
            self.preview = nil
            self.stats = ""
            self.cameraState = state
        }
    }

    func snapshotOutput(to url: URL) {
        renderQueue.sync {
            guard let lastOutput else { return }
            let image = CIImage(cvPixelBuffer: lastOutput)
            try? ciContext.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }
}
