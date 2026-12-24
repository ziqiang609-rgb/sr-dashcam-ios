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
    /// 最近一帧预览图（已转正并裁成竖屏 9:16，与检测框坐标一致）
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var statusMessage: String?

    /// 帧回调：已转换成竖屏 720x1280 BGRA 的 pixel buffer + 时间戳。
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

    /// 对检测框（归一化坐标，相对转正裁剪后的竖屏 9:16 画面）中心区域采样深度中位数（米）。
    /// 无深度图、样本不足或距离超出 LiDAR 可靠范围时返回 nil，调用方回退估算。
    func medianDepth(inCroppedBox box: CGRect) -> Double? {
        depthLock.lock()
        let depthMap = latestDepthMap
        let confidenceMap = latestConfidenceMap
        let capturedSize = latestCapturedSize
        depthLock.unlock()
        guard let depthMap, capturedSize.width > 0, capturedSize.height > 0 else { return nil }

        // 坐标映射（竖屏）：capturedImage / depthMap 始终是传感器原生横向
        // （如 1920x1440），检测框在「顺时针转正 90° + 中心裁 9:16」的竖屏画面上。
        // ① 裁剪框 → 转正后整图（1440x1920）归一化坐标 (rx, ry, rw, rh)；
        // ② 转正的逆映射：原图点 (u, v) 转正后为 (1-v, u)，
        //    故原图框 x=ry、y=1-rx-rw、宽=rh、高=rw（宽高互换，别写反）。
        let rotatedW = capturedSize.height
        let rotatedH = capturedSize.width
        let cropWidth = rotatedH * 9.0 / 16.0
        guard cropWidth <= rotatedW else { return nil }  // 格式异常时回退估算，不乱映射
        let cropX = (rotatedW - cropWidth) / 2
        let rx = (cropX + box.minX * cropWidth) / rotatedW
        let rw = box.width * cropWidth / rotatedW
        let ry = box.minY
        let rh = box.height
        let fullBox = CGRect(x: ry, y: 1 - rx - rw, width: rh, height: rw)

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

    /// capturedImage（YCbCr，约 1920x1440，传感器原生横向）顺时针转正 90°、
    /// 中心裁 9:16 并缩放到竖屏 720x1280 BGRA，与 AVCapture 模式的帧规格一致，
    /// 检测/录制/水印管线无需区分来源。深度采样坐标映射见 medianDepth。
    private func convertedBuffer(from captured: CVPixelBuffer) -> (CVPixelBuffer, CIImage)? {
        let width = CVPixelBufferGetWidth(captured)
        let height = CVPixelBufferGetHeight(captured)
        guard width > 0, height > 0 else { return nil }
        var image = CIImage(cvPixelBuffer: captured)
        // 竖屏转正：CIImage 坐标 y 轴向上，顺时针 90° 为 rotationAngle -π/2；
        // 旋转后 extent 原点偏移，平移回原点（尺寸变为 1440x1920）
        image = image.transformed(by: CGAffineTransform(rotationAngle: -.pi / 2))
        image = image.transformed(by: CGAffineTransform(
            translationX: -image.extent.minX, y: -image.extent.minY))
        // 中心裁 9:16（裁左右，高度不变）
        let cropWidth = image.extent.height * 9.0 / 16.0
        if image.extent.width > cropWidth {
            let cropX = (image.extent.width - cropWidth) / 2
            image = image.cropped(to: CGRect(x: cropX, y: 0,
                                             width: cropWidth, height: image.extent.height))
            image = image.transformed(by: CGAffineTransform(translationX: -cropX, y: 0))
        }
        let scale = 720.0 / image.extent.width
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        if bufferPool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 720,
                kCVPixelBufferHeightKey as String: 1280,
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
