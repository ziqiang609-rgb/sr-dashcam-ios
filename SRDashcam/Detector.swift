import Foundation
import Vision
import CoreML
import CoreVideo

/// YOLOv8n CoreML 实时检测器。
/// 模型为原始输出（predictions: [1, 84, 8400]），这里自己解码 + NMS；
/// 若模型带 NMS 管线（VNRecognizedObjectObservation）也兼容。
final class Detector {
    enum State {
        case loading
        case ready
        case failed(String)
    }

    private(set) var state: State = .loading
    private var request: VNCoreMLRequest?
    private let queue = DispatchQueue(label: "detector.queue", qos: .userInitiated)
    private var busy = false
    private var lastRun = Date.distantPast
    /// 检测节流：约每 120ms 一次，避免拖慢录制
    var minInterval: TimeInterval = 0.12
    var confidenceThreshold: Float = 0.35
    /// 当前主摄视场角（度）：广角约 70/55，超广角约 107/85，切换镜头时由 CameraManager 更新
    var horizontalFOVDegrees: Double = 70
    var verticalFOVDegrees: Double = 55

    var onDetections: (([Detection]) -> Void)?
    var onStateChange: ((State) -> Void)?

    func load() {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let model = try Self.loadModel()
                let vnModel = try VNCoreMLModel(for: model)
                let req = VNCoreMLRequest(model: vnModel) { [weak self] request, _ in
                    self?.handle(results: request.results)
                }
                req.imageCropAndScaleOption = .scaleFit
                self.request = req
                self.state = .ready
                DispatchQueue.main.async { self.onStateChange?(.ready) }
            } catch {
                let msg = "识别模型加载失败：\(error.localizedDescription)。行车记录仍可正常使用。"
                self.state = .failed(msg)
                DispatchQueue.main.async { self.onStateChange?(.failed(msg)) }
            }
        }
    }

    private static func loadModel() throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        // Xcode 构建时 .mlpackage 会被编译为 .mlmodelc 放入 app 包
        if let url = Bundle.main.url(forResource: "yolov8n", withExtension: "mlmodelc") {
            return try MLModel(contentsOf: url, configuration: config)
        }
        if let url = Bundle.main.url(forResource: "yolov8n", withExtension: "mlpackage") {
            let compiled = try MLModel.compileModel(at: url)
            return try MLModel(contentsOf: compiled, configuration: config)
        }
        throw NSError(domain: "Detector", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "app 包内没有 yolov8n 模型文件"])
    }

    /// 喂一帧摄像头画面（BGRA pixel buffer，横屏）
    func process(pixelBuffer: CVPixelBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastRun) >= minInterval else { return }
        queue.async { [weak self] in
            guard let self, !self.busy, let request = self.request else { return }
            self.busy = true
            self.lastRun = Date()
            self.currentImageSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                                           height: CVPixelBufferGetHeight(pixelBuffer))
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
            try? handler.perform([request])
            self.busy = false
        }
    }

    private var currentImageSize: CGSize = CGSize(width: 1280, height: 720)

    private func handle(results: [VNObservation]?) {
        guard let results else { return }
        var detections: [Detection] = []
        if let objects = results as? [VNRecognizedObjectObservation], !objects.isEmpty {
            detections = objects.compactMap { obs in
                guard let top = obs.labels.first,
                      let classId = Self.cocoId(forLabel: top.identifier),
                      TrafficClass.names[classId] != nil else { return nil }
                // Vision 坐标：左下原点归一化
                let b = obs.boundingBox
                let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
                return makeDetection(classId: classId, confidence: top.confidence, box: box)
            }
        } else if let feature = results.first as? VNCoreMLFeatureValueObservation,
                  let array = feature.featureValue.multiArrayValue {
            detections = decodeRaw(array)
        }
        let filtered = nms(detections)
        DispatchQueue.main.async { [weak self] in self?.onDetections?(filtered) }
    }

    /// 解码 YOLOv8 原始输出 [1, 84, 8400]（或转置 [1, 8400, 84]）
    private func decodeRaw(_ array: MLMultiArray) -> [Detection] {
        let shape = array.shape.map { $0.intValue }
        guard shape.count == 3 else { return [] }
        let channelsFirst: Bool
        let count: Int
        if shape[1] == 84 { channelsFirst = true; count = shape[2] }
        else if shape[2] == 84 { channelsFirst = false; count = shape[1] }
        else { return [] }

        func value(_ channel: Int, _ i: Int) -> Float {
            let idx = channelsFirst ? channel * count + i : i * 84 + channel
            return array[idx].floatValue
        }

        // scaleFit letterbox: 640x640 输入，画面按比例缩放居中
        let imgW = Double(currentImageSize.width)
        let imgH = Double(currentImageSize.height)
        let scale = min(640.0 / imgW, 640.0 / imgH)
        let padX = (640.0 - imgW * scale) / 2
        let padY = (640.0 - imgH * scale) / 2

        var out: [Detection] = []
        for i in 0..<count {
            // 找最高类别分
            var bestClass = -1
            var bestScore: Float = 0
            for c in 0..<80 {
                let s = value(4 + c, i)
                if s > bestScore { bestScore = s; bestClass = c }
            }
            guard bestScore >= confidenceThreshold,
                  TrafficClass.names[bestClass] != nil else { continue }
            let cx = Double(value(0, i)), cy = Double(value(1, i))
            let w = Double(value(2, i)), h = Double(value(3, i))
            // 640 坐标系 -> 原图归一化坐标
            let x = ((cx - w / 2) - padX) / scale / imgW
            let y = ((cy - h / 2) - padY) / scale / imgH
            let bw = w / scale / imgW
            let bh = h / scale / imgH
            let box = CGRect(x: x, y: y, width: bw, height: bh)
            if let det = makeDetection(classId: bestClass, confidence: bestScore, box: box) {
                out.append(det)
            }
        }
        return out
    }

    private func makeDetection(classId: Int, confidence: Float, box: CGRect) -> Detection? {
        guard box.width > 0.005, box.height > 0.005,
              box.midX > -0.1, box.midX < 1.1, box.midY > -0.1, box.midY < 1.1,
              let label = TrafficClass.names[classId] else { return nil }
        // 单目距离估算：按当前镜头垂直视场角
        let imgH = Double(currentImageSize.height)
        let focalPx = (imgH / 2) / tan(verticalFOVDegrees / 2 * Double.pi / 180)
        let boxHeightPx = max(Double(box.height) * imgH, 1)
        let realH = TrafficClass.realHeight[classId] ?? 1.5
        let distance = min(max(realH * focalPx / boxHeightPx, 2), 80)
        // 方位角：按当前镜头水平视场角
        let azimuth = (Double(box.midX) - 0.5) * horizontalFOVDegrees * Double.pi / 180
        return Detection(classId: classId, label: label, confidence: confidence,
                         box: box, distance: distance, azimuth: azimuth)
    }

    private func nms(_ detections: [Detection]) -> [Detection] {
        let sorted = detections.sorted { $0.confidence > $1.confidence }
        var kept: [Detection] = []
        for det in sorted {
            let overlaps = kept.contains { $0.classId == det.classId && iou($0.box, det.box) > 0.45 }
            if !overlaps { kept.append(det) }
            if kept.count >= 30 { break }
        }
        return kept
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = Double(inter.width * inter.height)
        let union = Double(a.width * a.height + b.width * b.height) - interArea
        return union > 0 ? interArea / union : 0
    }

    private static func cocoId(forLabel label: String) -> Int? {
        let map: [String: Int] = [
            "person": 0, "bicycle": 1, "car": 2, "motorcycle": 3,
            "bus": 5, "truck": 7, "traffic light": 9
        ]
        return map[label.lowercased()]
    }
}
