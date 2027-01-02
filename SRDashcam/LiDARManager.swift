import Foundation
import ARKit
import CoreImage
import UIKit

/// LiDAR 深度测距（ARKit sceneDepth）。
///
/// 与 AVCaptureSession 的关系（重要取舍）：
/// ARKit 会独占后置广角摄像头，无法与 AVCaptureSession 同时使用同一颗摄像头。
/// 因此本 app 采用「模式切换」：开启 LiDAR 时停掉 AVCaptureSession，
/// 改由 ARSession 提供每一帧 capturedImage，统一喂给检测器和录制管线
/// （见 CameraManager.ingestFrame）；关闭 LiDAR 时切回 AVCaptureSession
/// （单摄或多摄）。录制/水印/循环分段/紧急锁定在两种模式下共用同一套管线。
///
/// 深度范围说明：iPhone LiDAR 的 sceneDepth 有效距离约 5 米内，
/// 超出后深度值不可靠。因此只对采样中位数 ≤ 6 米的目标采用实测距离，
/// 更远的目标自动回退单目估算，界面会标注距离来源。
final class LiDARManager: NSObject, ObservableObject {
    /// 设备是否支持 LiDAR 深度（iPhone 12 Pro 及以后 Pro 系列等）
    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    @Published private(set) var isRunning = false
    /// 最近一帧预览图（已裁成横屏 16:9，与检测框坐标一致）
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var statusMessage: String?

    /// 帧回调：已转换成横屏 1280x720 BGRA 的 pixel buffer + 时间戳。
    /// 在 frameQueue 上调用（与录制 writer 同一队列，避免并发写 writer）。
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?

    private let session = ARSession()
    private let frameQueue: DispatchQueue
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var bufferPool: CVPixelBufferPool?
    private var lastPreviewAt = Date.distantPast

    // 最新深度图（depthLock 保护，检测回调在主线程采样）
    private let depthLock = NSLock()
    private var latestDepthMap: CVPixelBuffer?
    private var latestConfidenceMap: CVPixelBuffer?
    private var latestCapturedSize: CGSize = .zero

    init(frameQueue: DispatchQueue) {
        self.frameQueue = frameQueue
        super.init()
        session.delegate = self
        session.delegateQueue = frameQueue
    }

    func start() {
        guard Self.isSupported else {
            statusMessage = "本机不支持 LiDAR 深度，已使用单目估算距离。"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.planeDetection = []
        config.environmentTexturing = .none
        // 选一个支持 sceneDepth 的视频格式（优先 1920x1440@30）
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        if let preferred = formats.first(where: {
            $0.imageResolution.width == 1920 && $0.framesPerSecond == 30
        }) ?? formats.first {
            config.videoFormat = preferred
        }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        statusMessage = nil
    }

    func stop() {
        session.pause()
        isRunning = false
        previewImage = nil
        depthLock.lock()
        latestDepthMap = nil
        latestConfidenceMap = nil
        depthLock.unlock()
    }

    // MARK: - 深度采样

    /// 对检测框（归一化坐标，相对裁剪后的横屏 16:9 画面）中心区域采样深度中位数（米）。
    /// 无深度图、样本不足或距离超出 LiDAR 可靠范围时返回 nil，调用方回退估算。
    func medianDepth(inCroppedBox box: CGRect) -> Double? {
        depthLock.lock()
        let depthMap = latestDepthMap
        let confidenceMap = latestConfidenceMap
        let capturedSize = latestCapturedSize
        depthLock.unlock()
        guard let depthMap, capturedSize.width > 0, capturedSize.height > 0 else { return nil }

        // 坐标映射（2.5 横屏）：界面锁定 landscapeRight，capturedImage / depthMap
        // 为传感器原生横向（如 1920x1440）且方向与界面一致，不再旋转；
        // 检测框在「中心裁 16:9」（裁上下）的横屏画面上。
        // 故 x 不变，y 按裁剪带映射回整图：fullY = (cropY + boxY·cropH) / capturedH。
        // 【假设，未真机验证】landscapeRight 即传感器原生正向；若实测画面上下颠倒，
        // 预览/检测框仍自洽（同源帧），但需在此与 convertedBuffer 同步加 180° 旋转。
        let cropHeight = capturedSize.width * 9.0 / 16.0
        guard cropHeight <= capturedSize.height else { return nil }  // 格式异常时回退估算，不乱映射
        let cropY = (capturedSize.height - cropHeight) / 2
        let fullBox = CGRect(
            x: box.minX,
            y: (cropY + box.minY * cropHeight) / capturedSize.height,
            width: box.width,
            height: box.height * cropHeight / capturedSize.height)

        let depthW = CVPixelBufferGetWidth(depthMap)
        let depthH = CVPixelBufferGetHeight(depthMap)
        guard depthW > 0, depthH > 0 else { return nil }

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(depthMap)

        var confidenceBase: UnsafeMutableRawPointer?
        var confidenceBytesPerRow = 0
        var confidenceW = 0
        var confidenceH = 0
        if let confidenceMap {
            CVPixelBufferLockBaseAddress(confidenceMap, .readOnly)
            confidenceBase = CVPixelBufferGetBaseAddress(confidenceMap)
            confidenceBytesPerRow = CVPixelBufferGetBytesPerRow(confidenceMap)
            confidenceW = CVPixelBufferGetWidth(confidenceMap)
            confidenceH = CVPixelBufferGetHeight(confidenceMap)
        }
        defer {
            if let confidenceMap { CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly) }
        }

        // 在框中心 60% 区域内 7x7 网格采样，避开边缘背景
        var samples: [Double] = []
        let insetX = fullBox.width * 0.2
        let insetY = fullBox.height * 0.2
        let sampleRect = fullBox.insetBy(dx: insetX, dy: insetY)
        for row in 0..<7 {
            for col in 0..<7 {
                let nx = sampleRect.minX + sampleRect.width * CGFloat(col) / 6.0
                let ny = sampleRect.minY + sampleRect.height * CGFloat(row) / 6.0
                let px = min(max(Int(nx * CGFloat(depthW)), 0), depthW - 1)
                let py = min(max(Int(ny * CGFloat(depthH)), 0), depthH - 1)
                // 置信度过滤：只接受中/高置信（ARConfidenceLevel 1/2）
                if let confidenceBase, confidenceW > 0, confidenceH > 0 {
                    let cx = min(max(Int(nx * CGFloat(confidenceW)), 0), confidenceW - 1)
                    let cy = min(max(Int(ny * CGFloat(confidenceH)), 0), confidenceH - 1)
                    let level = confidenceBase
                        .advanced(by: cy * confidenceBytesPerRow + cx)
                        .load(as: UInt8.self)
                    if level < 1 { continue }
                }
                let value = base
                    .advanced(by: py * bytesPerRow + px * MemoryLayout<Float32>.size)
                    .load(as: Float32.self)
                let meters = Double(value)
                if meters.isFinite, meters >= 0.3, meters <= 6.0 {
                    samples.append(meters)
                }
            }
        }
        guard samples.count >= 5 else { return nil }
        samples.sort()
        return samples[samples.count / 2]
    }

    // MARK: - 帧转换

    /// capturedImage（YCbCr，约 1920x1440，传感器原生横向）中心裁 16:9
    /// 并缩放到横屏 1280x720 BGRA，与 AVCapture 模式的帧规格一致，
    /// 检测/录制/水印管线无需区分来源。深度采样坐标映射见 medianDepth。
    /// 界面锁定 landscapeRight 时原生帧方向即正向，不做旋转
    /// （假设未经真机验证，见 medianDepth 注释）。
    private func convertedBuffer(from captured: CVPixelBuffer) -> (CVPixelBuffer, CIImage)? {
        let width = CVPixelBufferGetWidth(captured)
        let height = CVPixelBufferGetHeight(captured)
        guard width > 0, height > 0 else { return nil }
        var image = CIImage(cvPixelBuffer: captured)
        // 中心裁 16:9（裁上下，宽度不变）。CIImage 坐标 y 轴向上，
        // 但居中裁剪上下对称，y 方向不影响结果；平移回原点后缩放。
        let cropHeight = image.extent.width * 9.0 / 16.0
        if image.extent.height > cropHeight {
            let cropY = (image.extent.height - cropHeight) / 2
            image = image.cropped(to: CGRect(x: 0, y: cropY,
                                             width: image.extent.width, height: cropHeight))
            image = image.transformed(by: CGAffineTransform(translationX: 0, y: -cropY))
        }
        let scale = 1280.0 / image.extent.width
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        if bufferPool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1280,
                kCVPixelBufferHeightKey as String: 720,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &bufferPool)
        }
        guard let pool = bufferPool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        ciContext.render(image, to: out)
        return (out, image)
    }
}

extension LiDARManager: ARSessionDelegate {
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // 保存最新深度图供检测回调采样
        depthLock.lock()
        latestDepthMap = frame.sceneDepth?.depthMap
        latestConfidenceMap = frame.sceneDepth?.confidenceMap
        latestCapturedSize = CGSize(width: CVPixelBufferGetWidth(frame.capturedImage),
                                    height: CVPixelBufferGetHeight(frame.capturedImage))
        depthLock.unlock()

        guard let (buffer, image) = convertedBuffer(from: frame.capturedImage) else { return }
        let time = CMTime(seconds: frame.timestamp, preferredTimescale: 600)
        onFrame?(buffer, time)

        // 预览图节流到约 15fps，避免主线程负担
        let now = Date()
        if now.timeIntervalSince(lastPreviewAt) >= 1.0 / 15.0 {
            lastPreviewAt = now
            if let cgImage = ciContext.createCGImage(image, from: image.extent) {
                let uiImage = UIImage(cgImage: cgImage)
                DispatchQueue.main.async { [weak self] in
                    self?.previewImage = uiImage
                }
            }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.isRunning = false
            self?.statusMessage = "LiDAR 启动失败：\(error.localizedDescription)。已回退单目估算。"
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        DispatchQueue.main.async { [weak self] in
            self?.statusMessage = "LiDAR 已被系统中断，深度测距暂停。"
        }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        DispatchQueue.main.async { [weak self] in
            self?.statusMessage = nil
        }
    }
}
