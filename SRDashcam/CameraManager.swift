import Foundation
import AVFoundation
import Combine
import CoreImage
import UIKit

/// 摄像头 + 行车记录录制（循环分段、水印烧录、紧急锁定）
///
/// 三种感知模式互斥切换（同一颗广角摄像头不能被多方同时占用）：
/// - 标准单摄：AVCaptureSession + 后置广角
/// - 多摄：AVCaptureMultiCamSession 同时开广角 + 超广角，
///   主摄画面做检测+录制，第二路画中画预览，点画中画切换主摄
/// - LiDAR：ARKit ARSession 独占广角，capturedImage 喂检测+录制，
///   sceneDepth 给检测框提供实测距离（见 LiDARManager）
/// 三种模式共用同一条 ingestFrame 帧管线（检测 + writer 录制）。
final class CameraManager: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var recordingSeconds: Double = 0
    @Published var clips: [Clip] = []
    @Published var cameraError: String?
    @Published var interruptedMessage: String?
    /// 已融合距离来源的检测结果（LiDAR 实测优先）
    @Published var detections: [Detection] = []
    /// 车道线检测结果（经典 CV）；检不出两侧为 nil，界面如实显示未检出/单侧
    @Published var laneLines: LaneLines = .none

    /// 分段时长（分钟），1/2/3 可选
    @Published var segmentMinutes: Int = 2
    /// 保留最近未锁定片段数
    let keepUnlocked = 6

    // MARK: - 模式状态

    enum Lens: String {
        case wide = "广角"
        case ultraWide = "超广角"
    }

    let lidarSupported = LiDARManager.isSupported
    let multiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported

    @Published private(set) var lidarEnabled = false
    @Published private(set) var multiCamEnabled = false
    /// 多摄模式下当前主摄（检测+录制用哪一路）
    @Published private(set) var activeLens: Lens = .wide
    /// 模式提示（不支持/降级原因等）
    @Published var modeMessage: String?

    /// 当前 AVCaptureSession（多摄时为 AVCaptureMultiCamSession 实例，切换模式会重建）
    @Published private(set) var session: AVCaptureSession = AVCaptureSession()
    /// 多摄两路预览层（连接在 session 配置阶段建好；单摄/LiDAR 模式为 nil）
    @Published private(set) var widePreviewLayer: AVCaptureVideoPreviewLayer?
    @Published private(set) var ultraWidePreviewLayer: AVCaptureVideoPreviewLayer?
    /// session 重建计数，供 SwiftUI 重建预览视图
    @Published private(set) var sessionGeneration = 0

    let detector = Detector()
    let lidar: LiDARManager
    private var cancellables: Set<AnyCancellable> = []
    weak var location: LocationManager?

    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let writerQueue = DispatchQueue(label: "camera.writer")
    private var wideOutput: AVCaptureVideoDataOutput?
    private var ultraWideOutput: AVCaptureVideoDataOutput?
    private var configured = false

    // 录制状态（只在 writerQueue 上访问）
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var segmentStartTime: CMTime?
    private var segmentWidth = 0
    private var segmentHeight = 0
    private var segmentFileName: String?
    private var segmentCreatedAt: Date?
    private var pendingLock = false
    private var wantsRecording = false

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var watermarkCache: (text: String, image: CIImage)?

    override init() {
        lidar = LiDARManager(frameQueue: writerQueue)
        super.init()
        clips = ClipStore.load()
        // 转发 LiDAR 的状态/预览变化，驱动界面刷新
        lidar.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 检测结果先融合 LiDAR 距离，再发布给界面
        detector.onDetections = { [weak self] raw in
            guard let self else { return }
            var enriched = raw
            if self.lidarEnabled {
                for i in enriched.indices {
                    if let depth = self.lidar.medianDepth(inCroppedBox: enriched[i].box) {
                        enriched[i].distance = depth
                        enriched[i].distanceSource = .lidar
                    }
                }
            }
            self.detections = enriched
        }
        detector.onLaneLines = { [weak self] lanes in
            self?.laneLines = lanes
        }
        lidar.onFrame = { [weak self] buffer, time in
            // 已在 writerQueue 上（LiDARManager.delegateQueue）
            self?.ingestFrame(pixelBuffer: buffer, time: time)
        }
    }

    // MARK: - 启动与模式切换

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.configureAndRun() }
                    else { self?.cameraError = "没有摄像头权限，请到系统设置里允许本应用使用摄像头。" }
                }
            }
        default:
            cameraError = "没有摄像头权限，请到系统设置里允许本应用使用摄像头。"
        }
    }

    /// 开关 LiDAR 模式。开启时停 AVCaptureSession（ARKit 独占广角），
    /// 录制中的片段先落盘保存，切换后可继续录制（新片段）。
    func setLiDAREnabled(_ enabled: Bool) {
        guard enabled != lidarEnabled else { return }
        if enabled, !lidarSupported {
            modeMessage = "本机不支持 LiDAR 深度（需 iPhone Pro 系列），已使用单目估算距离。"
            return
        }
        finishRecordingForModeSwitch()
        lidarEnabled = enabled
        if enabled {
            multiCamEnabled = false
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.session.isRunning { self.session.stopRunning() }
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.lidar.start()
                    self.modeMessage = "LiDAR 已开启：6 米内目标为实测距离，更远自动估算。"
                }
            }
        } else {
            lidar.stop()
            configured = false
            modeMessage = nil
            configureAndRun()
        }
    }

    /// 开关多摄模式（广角 + 超广角同时开）。与 LiDAR 互斥。
    func setMultiCamEnabled(_ enabled: Bool) {
        guard enabled != multiCamEnabled else { return }
        if enabled, !multiCamSupported {
            modeMessage = "本机不支持多摄像头同时工作，已使用单摄像头。"
            return
        }
        finishRecordingForModeSwitch()
        if enabled, lidarEnabled {
            lidarEnabled = false
            lidar.stop()
        }
        multiCamEnabled = enabled
        activeLens = .wide
        updateDetectorFOV()
        configured = false
        modeMessage = enabled ? "多摄已开启：点画中画切换主摄（检测+录制随主摄走）。" : nil
        configureAndRun()
    }

    /// 多摄模式下切换主摄（点画中画调用）
    func swapActiveLens() {
        guard multiCamEnabled else { return }
        activeLens = activeLens == .wide ? .ultraWide : .wide
        updateDetectorFOV()
    }

    private func updateDetectorFOV() {
        // 2.5 横屏：传感器长边水平（广角横70/纵55、超广角横107/纵85）。
        // 超广角视野更大，感知范围更宽；距离估算焦距随垂直视场角变化。
        if multiCamEnabled, activeLens == .ultraWide {
            detector.horizontalFOVDegrees = 107
            detector.verticalFOVDegrees = 85
        } else {
            detector.horizontalFOVDegrees = 70
            detector.verticalFOVDegrees = 55
        }
    }

    private func finishRecordingForModeSwitch() {
        guard isRecording else { return }
        // 模式切换会换帧来源/时间戳时钟，先把当前片段落盘
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.finishSegment()
            // wantsRecording 保持 true，新模式帧到达后自动开新片段
        }
    }

    // MARK: - AVCaptureSession 配置（单摄 / 多摄）

    private func configureAndRun() {
        sessionQueue.async { [weak self] in
            guard let self, !self.lidarEnabled else { return }
            if !self.configured {
                let ok = self.multiCamEnabled
                    ? self.configureMultiCam()
                    : self.configureSingleCam()
                guard ok else { return }
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.isRunning = true }
        }
    }

    private func makeVideoOutput() -> AVCaptureVideoDataOutput {
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: writerQueue)
        return output
    }

    private func configureSingleCam() -> Bool {
        let newSession = AVCaptureSession()
        newSession.beginConfiguration()
        // 2.5 横屏：预设 1280x720，连接设为 landscapeRight 后输出帧即横屏 1280x720（录像亦横屏）
        newSession.sessionPreset = .hd1280x720
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              newSession.canAddInput(input) else {
            newSession.commitConfiguration()
            DispatchQueue.main.async { self.cameraError = "无法打开后置摄像头。" }
            return false
        }
        newSession.addInput(input)
        let output = makeVideoOutput()
        if newSession.canAddOutput(output) {
            newSession.addOutput(output)
        }
        if let connection = output.connection(with: .video) {
            connection.videoOrientation = .landscapeRight  // 2.5 横屏，与界面锁定方向一致
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .auto
            }
        }
        newSession.commitConfiguration()
        wideOutput = output
        ultraWideOutput = nil
        DispatchQueue.main.async {
            self.session = newSession
            self.widePreviewLayer = nil
            self.ultraWidePreviewLayer = nil
            self.sessionGeneration += 1
        }
        return true
    }

    private func configureMultiCam() -> Bool {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            DispatchQueue.main.async {
                self.multiCamEnabled = false
                self.modeMessage = "本机不支持多摄像头同时工作，已使用单摄像头。"
            }
            return configureSingleCam()
        }
        let multiSession = AVCaptureMultiCamSession()
        multiSession.beginConfiguration()
        multiSession.sessionPreset = .inputPriority

        guard let wideDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let ultraDevice = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) else {
            multiSession.commitConfiguration()
            DispatchQueue.main.async {
                self.multiCamEnabled = false
                self.modeMessage = "未找到广角/超广角双摄，已使用单摄像头。"
            }
            return configureSingleCam()
        }

        // 为每颗摄像头选一个支持多摄的 720p 左右格式（传感器原生横向 1280x720，
        // 连接设为 landscapeRight 后输出帧为横屏 1280x720）
        for device in [wideDevice, ultraDevice] {
            if let format = device.formats.first(where: { format in
                guard format.isMultiCamSupported else { return false }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return dims.width == 1280 && dims.height == 720
            }) ?? device.formats.first(where: { $0.isMultiCamSupported }) {
                try? device.lockForConfiguration()
                device.activeFormat = format
                device.unlockForConfiguration()
            }
        }

        guard let wideInput = try? AVCaptureDeviceInput(device: wideDevice),
              let ultraInput = try? AVCaptureDeviceInput(device: ultraDevice),
              multiSession.canAddInput(wideInput),
              multiSession.canAddInput(ultraInput) else {
            multiSession.commitConfiguration()
            DispatchQueue.main.async {
                self.multiCamEnabled = false
                self.modeMessage = "多摄初始化失败，已使用单摄像头。"
            }
            return configureSingleCam()
        }
        multiSession.addInputWithNoConnections(wideInput)
        multiSession.addInputWithNoConnections(ultraInput)

        let wideOut = makeVideoOutput()
        let ultraOut = makeVideoOutput()
        guard multiSession.canAddOutput(wideOut), multiSession.canAddOutput(ultraOut) else {
            multiSession.commitConfiguration()
            DispatchQueue.main.async {
                self.multiCamEnabled = false
                self.modeMessage = "多摄输出初始化失败，已使用单摄像头。"
            }
            return configureSingleCam()
        }
        multiSession.addOutputWithNoConnections(wideOut)
        multiSession.addOutputWithNoConnections(ultraOut)

        guard let widePort = wideInput.ports.first(where: { $0.mediaType == .video }),
              let ultraPort = ultraInput.ports.first(where: { $0.mediaType == .video }) else {
            multiSession.commitConfiguration()
            return configureSingleCam()
        }
        let wideConnection = AVCaptureConnection(inputPorts: [widePort], output: wideOut)
        let ultraConnection = AVCaptureConnection(inputPorts: [ultraPort], output: ultraOut)
        for connection in [wideConnection, ultraConnection] {
            connection.videoOrientation = .landscapeRight  // 2.5 横屏，与界面锁定方向一致
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .auto
            }
            if multiSession.canAddConnection(connection) {
                multiSession.addConnection(connection)
            }
        }
        // 两路预览层也在配置阶段建好连接（运行中再加连接不安全）
        let wideLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: multiSession)
        wideLayer.videoGravity = .resizeAspectFill
        let widePreviewConnection = AVCaptureConnection(inputPort: widePort,
                                                        videoPreviewLayer: wideLayer)
        widePreviewConnection.videoOrientation = .landscapeRight  // 2.5 横屏，与界面锁定方向一致
        if multiSession.canAddConnection(widePreviewConnection) {
            multiSession.addConnection(widePreviewConnection)
        }
        let ultraLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: multiSession)
        ultraLayer.videoGravity = .resizeAspectFill
        let ultraPreviewConnection = AVCaptureConnection(inputPort: ultraPort,
                                                         videoPreviewLayer: ultraLayer)
        ultraPreviewConnection.videoOrientation = .landscapeRight  // 2.5 横屏，与界面锁定方向一致
        if multiSession.canAddConnection(ultraPreviewConnection) {
            multiSession.addConnection(ultraPreviewConnection)
        }
        multiSession.commitConfiguration()

        // 硬件成本超限时系统会降帧/停一路，提前提示
        if multiSession.hardwareCost > 1.0 {
            DispatchQueue.main.async {
                self.modeMessage = "多摄硬件负载较高，可能降帧；如卡顿请关闭多摄。"
            }
        }

        wideOutput = wideOut
        ultraWideOutput = ultraOut
        DispatchQueue.main.async {
            self.session = multiSession
            self.widePreviewLayer = wideLayer
            self.ultraWidePreviewLayer = ultraLayer
            self.sessionGeneration += 1
        }
        return true
    }

    // MARK: - 录制控制

    func toggleRecording() {
        if isRecording { stopRecording(reason: nil) } else { startRecording() }
    }

    func startRecording() {
        writerQueue.async { [weak self] in
            guard let self, !self.wantsRecording else { return }
            self.wantsRecording = true
            DispatchQueue.main.async {
                self.isRecording = true
                self.recordingSeconds = 0
            }
            // 第一帧到达时真正建 writer（需要知道画面尺寸）
        }
    }

    func stopRecording(reason: String?) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.wantsRecording = false
            self.finishSegment()
            DispatchQueue.main.async {
                self.isRecording = false
                self.recordingSeconds = 0
                if let reason { self.interruptedMessage = reason }
            }
        }
    }

    /// 紧急锁定当前片段（不被循环覆盖）
    func lockCurrentSegment() {
        writerQueue.async { [weak self] in
            self?.pendingLock = true
        }
    }

    /// 切后台：自动停录保存，回前台提示
    func handleBackground() {
        if isRecording {
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm:ss"
            stopRecording(reason: "录制已在 \(fmt.string(from: Date())) 因切后台/锁屏中断，已录部分已保存。")
        }
        if lidarEnabled {
            lidar.stop()
        }
    }

    /// 回前台：LiDAR 模式需要重新启动 ARSession
    func handleForeground() {
        if lidarEnabled, !lidar.isRunning {
            lidar.start()
        }
    }

    // MARK: - 片段管理

    func deleteClip(_ clip: Clip) {
        try? FileManager.default.removeItem(at: clip.url)
        clips.removeAll { $0.id == clip.id }
        ClipStore.save(clips)
    }

    func toggleLock(_ clip: Clip) {
        if let idx = clips.firstIndex(where: { $0.id == clip.id }) {
            clips[idx].locked.toggle()
            ClipStore.save(clips)
        }
    }

    private func registerClip(fileName: String, createdAt: Date, duration: Double, locked: Bool) {
        let url = ClipStore.directory.appendingPathComponent(fileName)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let clip = Clip(id: (fileName as NSString).deletingPathExtension,
                        fileName: fileName, createdAt: createdAt,
                        duration: duration, locked: locked, sizeBytes: size)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.clips.insert(clip, at: 0)
            // 循环覆盖：未锁定只保留最近 keepUnlocked 段
            var unlocked = self.clips.filter { !$0.locked }
            while unlocked.count > self.keepUnlocked {
                let oldest = unlocked.removeLast()
                try? FileManager.default.removeItem(at: oldest.url)
                self.clips.removeAll { $0.id == oldest.id }
            }
            ClipStore.save(self.clips)
        }
    }

    // MARK: - 帧管线（writerQueue）

    /// 三种模式共用的帧入口：检测 + 录制
    func ingestFrame(pixelBuffer: CVPixelBuffer, time: CMTime) {
        detector.process(pixelBuffer: pixelBuffer)

        guard wantsRecording else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // 模式/镜头切换导致尺寸或时间戳时钟变化时，先落盘当前片段再开新段
        if writer != nil, (width != segmentWidth || height != segmentHeight) {
            finishSegment()
        }
        if writer == nil {
            beginSegment(width: width, height: height, at: time)
        }
        guard let start = segmentStartTime, let input = writerInput, let adaptor else { return }
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(time, start))
        if elapsed < 0 {
            finishSegment()
            beginSegment(width: width, height: height, at: time)
            return
        }
        DispatchQueue.main.async { [weak self] in self?.recordingSeconds = elapsed }

        // 到分段时长：切下一段
        if elapsed >= Double(segmentMinutes * 60) {
            finishSegment()
            beginSegment(width: width, height: height, at: time)
            return
        }
        guard input.isReadyForMoreMediaData else { return }
        if let buffer = watermarkedBuffer(from: pixelBuffer) {
            adaptor.append(buffer, withPresentationTime: time)
        } else {
            adaptor.append(pixelBuffer, withPresentationTime: time)
        }
    }

    private func beginSegment(width: Int, height: Int, at time: CMTime) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        let name = "SR_\(fmt.string(from: Date())).mp4"
        let url = ClipStore.directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ])
        guard writer.canAdd(input) else { return }
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: time)
        self.writer = writer
        self.writerInput = input
        self.adaptor = adaptor
        self.segmentStartTime = time
        self.segmentWidth = width
        self.segmentHeight = height
        self.segmentFileName = name
        self.segmentCreatedAt = Date()
    }

    private func finishSegment() {
        guard let writer, let input = writerInput,
              let fileName = segmentFileName, let createdAt = segmentCreatedAt else {
            self.writer = nil; self.writerInput = nil; self.adaptor = nil
            return
        }
        let duration = segmentStartTime.map { _ in recordingSeconds } ?? 0
        let locked = pendingLock
        pendingLock = false
        input.markAsFinished()
        self.writer = nil; self.writerInput = nil; self.adaptor = nil
        self.segmentStartTime = nil; self.segmentFileName = nil; self.segmentCreatedAt = nil
        writer.finishWriting { [weak self] in
            if writer.status == .completed {
                self?.registerClip(fileName: fileName, createdAt: createdAt,
                                   duration: duration, locked: locked)
            }
        }
    }

    /// 把时间+车速水印烧录进帧，返回新 pixel buffer
    private func watermarkedBuffer(from source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = adaptor?.pixelBufferPool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        var image = CIImage(cvPixelBuffer: source)
        let text = location?.watermarkText() ?? ""
        if !text.isEmpty {
            if watermarkCache?.text != text {
                watermarkCache = (text, Self.makeWatermarkImage(text: text, width: image.extent.width))
            }
            if let wm = watermarkCache?.image {
                image = wm.composited(over: image)
            }
        }
        ciContext.render(image, to: out)
        return out
    }

    private static func makeWatermarkImage(text: String, width: CGFloat) -> CIImage {
        let height: CGFloat = 44
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: size)
        let uiImage = renderer.image { ctx in
            UIColor.black.withAlphaComponent(0.45).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // 横屏帧宽 1280，水印一行放时间+车速+坐标绰绰有余；窄帧时字号减小防溢出
            let fontSize: CGFloat = width >= 1000 ? 26 : 19
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            (text as NSString).draw(at: CGPoint(x: 16, y: 8), withAttributes: attrs)
        }
        return CIImage(image: uiImage) ?? CIImage.empty()
    }
}

// MARK: - 帧回调（单摄 / 多摄）

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // 多摄时只有主摄那一路进检测+录制管线，第二路仅预览
        if multiCamEnabled {
            let isActive = (activeLens == .wide && output === wideOutput)
                || (activeLens == .ultraWide && output === ultraWideOutput)
            guard isActive else { return }
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        ingestFrame(pixelBuffer: pixelBuffer, time: time)
    }
}
