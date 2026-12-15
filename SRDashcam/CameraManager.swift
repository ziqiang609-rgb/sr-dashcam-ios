import Foundation
import AVFoundation
import CoreImage
import UIKit

/// 摄像头 + 行车记录录制（循环分段、水印烧录、紧急锁定）
final class CameraManager: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var recordingSeconds: Double = 0
    @Published var clips: [Clip] = []
    @Published var cameraError: String?
    @Published var interruptedMessage: String?

    /// 分段时长（分钟），1/2/3 可选
    @Published var segmentMinutes: Int = 2
    /// 保留最近未锁定片段数
    let keepUnlocked = 6

    let session = AVCaptureSession()
    let detector = Detector()
    weak var location: LocationManager?

    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let writerQueue = DispatchQueue(label: "camera.writer")
    private var videoOutput: AVCaptureVideoDataOutput?
    private var configured = false

    // 录制状态（只在 writerQueue 上访问）
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var segmentStartTime: CMTime?
    private var segmentFileName: String?
    private var segmentCreatedAt: Date?
    private var pendingLock = false
    private var wantsRecording = false

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var watermarkCache: (text: String, image: CIImage)?

    override init() {
        super.init()
        clips = ClipStore.load()
    }

    // MARK: - 摄像头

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

    private func configureAndRun() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                self.session.beginConfiguration()
                self.session.sessionPreset = .hd1280x720
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.cameraError = "无法打开后置摄像头。" }
                    return
                }
                self.session.addInput(input)
                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.writerQueue)
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }
                if let connection = output.connection(with: .video) {
                    connection.videoOrientation = .landscapeRight
                    if connection.isVideoStabilizationSupported {
                        connection.preferredVideoStabilizationMode = .auto
                    }
                }
                self.videoOutput = output
                self.session.commitConfiguration()
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.isRunning = true }
        }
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

    // MARK: - Writer（writerQueue）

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
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 26, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            (text as NSString).draw(at: CGPoint(x: 16, y: 8), withAttributes: attrs)
        }
        return CIImage(image: uiImage) ?? CIImage.empty()
    }
}

// MARK: - 帧回调

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 实时检测（内部节流）
        detector.process(pixelBuffer: pixelBuffer)

        guard wantsRecording else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        if writer == nil {
            beginSegment(width: width, height: height, at: time)
        }
        guard let start = segmentStartTime, let input = writerInput, let adaptor else { return }
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(time, start))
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
}
