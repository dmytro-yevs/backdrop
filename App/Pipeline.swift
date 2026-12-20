import AppKit
import AVFoundation
import CoreImage
import Metal

enum BackgroundStyle: String, CaseIterable, Identifiable {
    case blur, image
    var id: Self { self }
    var title: String { self == .blur ? "Blur" : "Media" }
}

enum CameraState: Equatable {
    case starting, running, noCamera, denied
}

private struct RenderSettings {
    var effectOn = true
    var style: BackgroundStyle = .blur
    var softness = 1.0
    var blurStrength = 0.5
    var imageBlur = 0.0
    var background: Media?
    var layers: [(layer: Layer, media: Media)] = []
    var touchUp = TouchUp()
    var usesDistance = true
    var size = Pipeline.size720
}

final class Pipeline: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let size1080 = CGSize(width: 1920, height: 1080)
    static let size720 = CGSize(width: 1280, height: 720)
    private var outputSize = Pipeline.size720

    @Published var cameras: [AVCaptureDevice] = []
    @Published var cameraID = "" { didSet { if cameraID != oldValue { configureSession() } } }
    @Published var effectOn: Bool { didSet { defaults.set(effectOn, forKey: "effectOn"); pushSettings() } }
    @Published var style: BackgroundStyle { didSet { defaults.set(style.rawValue, forKey: "style"); pushSettings(); updatePlayback() } }
    @Published var softness: Double { didSet { defaults.set(softness, forKey: "softness"); pushSettings() } }
    @Published var blurStrength: Double { didSet { defaults.set(blurStrength, forKey: "blurStrength"); pushSettings() } }
    @Published var backgroundURL: URL? { didSet { defaults.set(backgroundURL?.path, forKey: "background"); loadBackground() } }
    @Published var frameRate: Int { didSet { defaults.set(frameRate, forKey: "frameRate"); lock.lock(); frameInterval = 1 / Double(frameRate); lock.unlock(); applyFrameRate() } }
    @Published var matteQuality: MatteQuality { didSet { defaults.set(matteQuality.rawValue, forKey: "matteQuality"); if matteQuality != oldValue { loadMatte() } } }
    @Published var usesDistance: Bool { didSet { defaults.set(usesDistance, forKey: "usesDistance"); pushSettings() } }
    @Published var touchUp: TouchUp { didSet { touchUp.save(in: defaults); pushSettings() } }
    @Published var imageBlur: Double { didSet { defaults.set(imageBlur, forKey: "imageBlur"); pushSettings() } }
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
    private var matte: PersonMatte?
    private var depth: SceneDepth?
    let layerStack = LayerStack()
    private let sink = VirtualCameraSink()
    private let lock = NSLock()
    private var settings = RenderSettings()
    private var background: Media?
    private var outputPool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var reconnectTimer: Timer?
    private var fixtureTimer: DispatchSourceTimer?
    private var started = false
    private var frames = 0
    private var delay = 0.0
    private var previewWanted = false
    private var frameInterval = 1.0 / 30
    private var nextFrameTime = 0.0
    private var statsStart = CACurrentMediaTime()
    private(set) var lastOutput: CVPixelBuffer?

    override init() {
        effectOn = defaults.object(forKey: "effectOn") as? Bool ?? true
        style = BackgroundStyle(rawValue: defaults.string(forKey: "style") ?? "") ?? .blur
        softness = defaults.object(forKey: "softness") as? Double ?? 1.0
        blurStrength = defaults.object(forKey: "blurStrength") as? Double ?? 0.5
        imageBlur = defaults.object(forKey: "imageBlur") as? Double ?? 0
        touchUp = TouchUp.saved(in: defaults)
        let chosen = MatteQuality(rawValue: defaults.string(forKey: "matteQuality") ?? "") ?? MatteQuality.available[0]
        matteQuality = MatteQuality.available.contains(chosen) ? chosen : .best
        usesDistance = defaults.object(forKey: "usesDistance") as? Bool ?? true
        let rate = defaults.object(forKey: "frameRate") as? Int ?? 30
        frameRate = rate
        frameInterval = 1 / Double(rate)
        backgroundURL = defaults.string(forKey: "background").map { URL(fileURLWithPath: $0) }
        super.init()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)
        layerStack.onChange = { [weak self] _ in self?.pushSettings() }
        // Loading the model takes a moment; frames wait for it, so the real background never shows.
        let quality = matteQuality
        videoQueue.async {
            self.matte = (try? PersonMatte(quality)) ?? (try! PersonMatte(.best))
            self.depth = try? SceneDepth()
        }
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
        pushSettings()
        sessionQueue.async {
            guard !self.session.inputs.isEmpty else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = self.preset(for: size)
            self.session.commitConfiguration()
            self.setCameraRate()
        }
    }

    private func applyFrameRate() {
        sessionQueue.async { self.setCameraRate() }
    }

    /// Cameras may start slower than they can go, for example at 24 fps. Called on `sessionQueue`.
    private func setCameraRate() {
        guard let device = (session.inputs.first as? AVCaptureDeviceInput)?.device else { return }
        lock.lock()
        let wanted = 1 / frameInterval
        lock.unlock()
        let ranges = device.activeFormat.videoSupportedFrameRateRanges.sorted { $0.maxFrameRate < $1.maxFrameRate }
        guard let range = ranges.first(where: { $0.maxFrameRate > wanted - 0.5 }) ?? ranges.last, (try? device.lockForConfiguration()) != nil else { return }
        let duration = range.minFrameRate < wanted - 0.5 && range.maxFrameRate > wanted + 0.5 ? CMTime(seconds: 1 / wanted, preferredTimescale: 600) : range.minFrameDuration
        device.activeVideoMinFrameDuration = duration
        device.unlockForConfiguration()
    }

    private func preset(for size: CGSize) -> AVCaptureSession.Preset {
        let wanted: AVCaptureSession.Preset = size == Self.size1080 ? .hd1920x1080 : .hd1280x720
        return session.canSetSessionPreset(wanted) ? wanted : .high
    }

    private func updateCapture() {
        let want = panelVisible || viewerActive
        guard want != wantsCapture, fixtureTimer == nil else { return }
        wantsCapture = want
        updatePlayback()
        sessionQueue.async {
            if want, !self.session.inputs.isEmpty, !self.session.isRunning {
                self.session.startRunning()
                self.setCameraRate()
            } else if !want, self.session.isRunning {
                self.session.stopRunning()
            }
        }
        if !want { stats = "" }
    }

    private func updatePlayback() {
        let playing = wantsCapture || fixtureTimer != nil
        background?.setPlaying(playing && style == .image)
        layerStack.setPlaying(playing)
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
            self?.process(buffer, time: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        timer.resume()
        fixtureTimer = timer
        updatePlayback()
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
            if ok { self.setCameraRate() }
            if ok, want, !self.session.isRunning { self.session.startRunning() }
            if !ok {
                DispatchQueue.main.async { self.cameraState = .noCamera }
            }
        }
    }

    private func loadMatte() {
        let quality = matteQuality
        // Loaded aside, so the old model keeps working meanwhile.
        DispatchQueue.global(qos: .userInitiated).async {
            guard let next = try? PersonMatte(quality) else { return }
            self.videoQueue.async { self.matte = next }
        }
    }

    private func loadBackground() {
        background = backgroundURL.flatMap(MediaFile.open)
        pushSettings()
        updatePlayback()
    }

    private func pushSettings() {
        let next = RenderSettings(effectOn: effectOn, style: style, softness: softness, blurStrength: blurStrength, imageBlur: imageBlur, background: background, layers: layerStack.visible, touchUp: touchUp, usesDistance: usesDistance, size: outputSize)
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
        process(pixelBuffer, time: time)
    }

    /// Called on `videoQueue`.
    private func process(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        let arrived = CACurrentMediaTime()
        lock.lock()
        let current = settings
        let wantPreview = previewWanted
        lock.unlock()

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

        var usedMask: CVPixelBuffer?
        if current.effectOn {
            // Without a mask the frame is dropped: showing it would uncover the background.
            compositor.prepare(frame: pixelBuffer, touchUp: current.touchUp)
            guard let (mask, small) = matte?.mask(for: pixelBuffer) else { return }
            usedMask = mask
            if current.usesDistance { depth?.removeFar(from: mask, frame: small) }
            let scale = Float(current.size.width / 1920)
            let background: Compositor.Background
            if current.style == .image, let picture = current.background?.current {
                background = .media(picture, radius: Float(current.imageBlur) * 96 * scale)
            } else {
                background = .blur(radius: Float(16 + current.blurStrength * 80) * scale)
            }
            let layers = current.layers.compactMap { item in item.media.current.map { (item.layer, $0) } }
            guard compositor.render(frame: pixelBuffer, mask: mask, background: background, layers: layers, touchUp: current.touchUp, softness: Float(current.softness) * scale, to: outputBuffer) else { return }
        } else {
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            let frame = source.transformed(by: Self.fillTransform(from: source.extent, to: current.size))
            ciContext.render(frame, to: outputBuffer, bounds: CGRect(origin: .zero, size: current.size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        sink.send(outputBuffer, presentationTime: time)
        if let usedMask, current.usesDistance { depth?.study(pixelBuffer, mask: usedMask) }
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
        DispatchQueue.main.async {
            self.preview = nil
            self.stats = ""
            self.cameraState = state
        }
    }

    func snapshotOutput(to url: URL) {
        videoQueue.sync {
            guard let lastOutput else { return }
            let image = CIImage(cvPixelBuffer: lastOutput)
            try? ciContext.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }
}
