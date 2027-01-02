import Foundation
import Vision
import CoreML
import CoreVideo

/// 可切换的识别模型（均为 YOLOv8 CoreML，640 输入、原始输出，解码逻辑共用）。
/// n 最快、s 更准更慢、m 最准最慢，可在界面底部切换对比。
enum DetectionModel: String, CaseIterable, Identifiable {
    case yolov8n
    case yolov8s
    case yolov8m

    var id: String { rawValue }
    /// app 包内模型资源名（.mlmodelc / .mlpackage）
    var resourceName: String { rawValue }
    var displayName: String {
        switch self {
        case .yolov8n: return "YOLOv8n"
        case .yolov8s: return "YOLOv8s"
        case .yolov8m: return "YOLOv8m"
        }
    }
    var note: String {
        switch self {
        case .yolov8n: return "最快"
        case .yolov8s: return "更准"
        case .yolov8m: return "最准·最慢"
        }
    }
}

/// YOLOv8 CoreML 实时检测器（n/s/m 可切换）。
/// 模型为原始输出（predictions: [1, 84, 8400]），这里自己解码 + NMS；
/// 若模型带 NMS 管线（VNRecognizedObjectObservation）也兼容。
final class Detector {
    enum State {
        case loading(DetectionModel)
        case ready(DetectionModel)
        case failed(DetectionModel, String)
    }

    /// UserDefaults 记忆上次选择的模型
    private static let defaultsKey = "detector.selectedModel"
    static func savedModel() -> DetectionModel {
        if let raw = UserDefaults.standard.string(forKey: defaultsKey),
           let model = DetectionModel(rawValue: raw) {
            return model
        }
        return .yolov8n
    }

    private(set) var state: State = .loading(savedModel())
    /// 当前生效（或正在加载）的模型
    private(set) var currentModel: DetectionModel = savedModel()
    private var request: VNCoreMLRequest?
    private let queue = DispatchQueue(label: "detector.queue", qos: .userInitiated)
    private var busy = false
    private var lastRun = Date.distantPast
    /// 检测节流：约每 120ms 一次，避免拖慢录制
    var minInterval: TimeInterval = 0.12
    /// 解码阶段的最低预筛阈值；最终按类别再过滤（见 threshold(forClass:)）
    var confidenceThreshold: Float = 0.45

    /// 按类别的置信度阈值：车辆类 ≥0.45，自行车/摩托/行人易误报故 ≥0.55
    private func threshold(forClass classId: Int) -> Float {
        switch classId {
        case 2, 5, 7: return 0.45          // 汽车 / 公交 / 货车
        case 0, 1, 3: return 0.55          // 行人 / 自行车 / 摩托
        default: return 0.50               // 交通灯等
        }
    }

    /// 简单跟踪：目标需连续约 3 帧稳定出现才对外显示，滤掉单帧误报
    private struct Track {
        var classId: Int
        var box: CGRect
        var hits: Int
        var misses: Int
        var last: Detection
    }
    private var tracks: [Track] = []
    private let requiredHits = 3
    /// 当前主摄视场角（度，2.5 横屏）：手机横放时传感器长边水平——
    /// 广角约横 70 / 纵 55，超广角约横 107 / 纵 85，切换镜头时由 CameraManager 更新。
    /// 方位角用水平视场角、距离估算焦距用垂直视场角，两者不可写反。
    /// 注：帧为 16:9 中心裁剪（传感器 4:3 裁上下），纵向有效视场比整传感器更窄，
    /// 上述数值是沿用既有近似，未经真机标定，距离仍只是估算。
    var horizontalFOVDegrees: Double = 70
    var verticalFOVDegrees: Double = 55

    var onDetections: (([Detection]) -> Void)?
    /// 车道线结果（经典 CV，见 LaneDetector）；检不出时两侧为 nil，不画假线
    var onLaneLines: ((LaneLines) -> Void)?
    private let laneDetector = LaneDetector()
    private let laneQueue = DispatchQueue(label: "detector.lane", qos: .utility)
    private var laneBusy = false
    private let laneLock = NSLock()  // 保护 laneBusy（帧管线线程置位、laneQueue 清除）
    private var lastLaneRun = Date.distantPast
    /// 车道线检测节流：约每 250ms 一次（独立队列，不阻塞 YOLO 推理与录制）
    var laneMinInterval: TimeInterval = 0.25
    var onStateChange: ((State) -> Void)?
    /// 每帧推理统计：当前模型、推理耗时（毫秒）、本帧检出数（过滤后显示数）
    var onStats: ((DetectionModel, Double, Int) -> Void)?
    /// 本帧推理开始时间（handle 回调在 perform 内触发，据此算含解码的耗时）
    private var inferenceStart = Date()

    /// 启动时加载上次选择的模型
    func load() {
        switchModel(Self.savedModel())
    }

    /// 切换识别模型：新模型在检测队列上加载成功后才替换旧请求，
    /// 加载期间旧模型继续工作（帧会短暂排队，过期帧直接丢弃）；
    /// 加载失败保留旧模型并上报。选择写入 UserDefaults 记忆。
    func switchModel(_ model: DetectionModel) {
        state = .loading(model)
        DispatchQueue.main.async { [weak self] in self?.onStateChange?(.loading(model)) }
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let mlModel = try Self.loadModel(named: model.resourceName)
                let vnModel = try VNCoreMLModel(for: mlModel)
                let req = VNCoreMLRequest(model: vnModel) { [weak self] request, _ in
                    self?.handle(results: request.results)
                }
                req.imageCropAndScaleOption = .scaleFit
                self.request = req
                self.currentModel = model
                UserDefaults.standard.set(model.rawValue, forKey: Self.defaultsKey)
                self.tracks.removeAll()  // 换模型后跟踪重新确认，避免旧框残留
                self.state = .ready(model)
                DispatchQueue.main.async { self.onStateChange?(.ready(model)) }
            } catch {
                let msg = "\(model.displayName) 加载失败：\(error.localizedDescription)。仍用原模型，行车记录不受影响。"
                self.state = .failed(model, msg)
                DispatchQueue.main.async { self.onStateChange?(.failed(model, msg)) }
            }
        }
    }

    private static func loadModel(named name: String) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        // Xcode 构建时 .mlpackage 会被编译为 .mlmodelc 放入 app 包
        if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
            return try MLModel(contentsOf: url, configuration: config)
        }
        if let url = Bundle.main.url(forResource: name, withExtension: "mlpackage") {
            let compiled = try MLModel.compileModel(at: url)
            return try MLModel(contentsOf: compiled, configuration: config)
        }
        throw NSError(domain: "Detector", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "app 包内没有 \(name) 模型文件"])
    }

    /// 喂一帧摄像头画面（BGRA pixel buffer，横屏 1280x720，方向已由采集连接转正）
    func process(pixelBuffer: CVPixelBuffer) {
        let now = Date()
        processLaneIfDue(pixelBuffer: pixelBuffer, now: now)
        guard now.timeIntervalSince(lastRun) >= minInterval else { return }
        queue.async { [weak self] in
            // 切换模型加载期间帧会排队，过期帧直接丢，避免用旧画面推理
            guard let self, !self.busy, let request = self.request,
                  Date().timeIntervalSince(now) < 0.35 else { return }
            self.busy = true
            self.lastRun = Date()
            self.currentImageSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                                           height: CVPixelBufferGetHeight(pixelBuffer))
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
            self.inferenceStart = Date()
            try? handler.perform([request])
            self.busy = false
        }
    }

    /// 车道线检测入口：与 YOLO 共用同一帧流（三模式 ingestFrame），
    /// 独立节流 + 独立队列；上一帧未算完直接丢帧，不排队积压。
    /// lastLaneRun 只在帧管线线程（writerQueue）读写，laneBusy 由 laneLock 保护。
    private func processLaneIfDue(pixelBuffer: CVPixelBuffer, now: Date) {
        guard now.timeIntervalSince(lastLaneRun) >= laneMinInterval else { return }
        laneLock.lock()
        if laneBusy { laneLock.unlock(); return }
        laneBusy = true
        laneLock.unlock()
        lastLaneRun = now
        laneQueue.async { [weak self] in
            guard let self else { return }
            let lanes = self.laneDetector.process(pixelBuffer: pixelBuffer)
            self.laneLock.lock()
            self.laneBusy = false
            self.laneLock.unlock()
            DispatchQueue.main.async { self.onLaneLines?(lanes) }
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
        let filtered = stabilize(nms(detections))
        let model = currentModel
        let ms = Date().timeIntervalSince(inferenceStart) * 1000
        DispatchQueue.main.async { [weak self] in
            self?.onDetections?(filtered)
            self?.onStats?(model, ms, filtered.count)
        }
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

        // 面积过滤：占画面 >55%，或宽/高 >92% 画面的框基本是误报
        // （如车内朝前拍时整个画面被识别成一辆「自行车」）
        let area = Double(box.width * box.height)
        guard area <= 0.55, box.width <= 0.92, box.height <= 0.92 else { return nil }

        // 边缘大框降权：贴边越多、面积越大，要求置信度越高
        var required = threshold(forClass: classId)
        let edgeTouches = [box.minX <= 0.02, box.maxX >= 0.98,
                           box.minY <= 0.02, box.maxY >= 0.98].filter { $0 }.count
        if edgeTouches >= 3 { required += 0.20 }
        else if edgeTouches >= 2 && area > 0.30 { required += 0.15 }
        else if edgeTouches >= 1 && area > 0.40 { required += 0.10 }
        guard confidence >= required else { return nil }

        // 宽高比合理性（按像素宽高比，归一化坐标需乘画面宽高比还原）
        let imgAspect = Double(currentImageSize.width) / max(Double(currentImageSize.height), 1)
        let aspect = Double(box.width) * imgAspect / Double(box.height)
        let range: ClosedRange<Double>
        switch classId {
        case 0: range = 0.15...0.85        // 行人：竖长，不应过宽
        case 1: range = 0.35...1.90        // 自行车
        case 3: range = 0.35...1.80        // 摩托
        case 2: range = 0.55...3.20        // 汽车：正后方约 1.1，侧面可达约 2.8
        case 5, 7: range = 0.50...3.50     // 公交 / 货车
        case 9: range = 0.20...1.20        // 交通灯
        default: range = 0.10...4.00
        }
        guard range.contains(aspect) else { return nil }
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

    /// 多帧稳定过滤：与上一帧同类别且位置接近（IoU>0.3 或中心距<0.12）视为同一目标，
    /// 连续命中约 3 帧才显示；短暂漏检 1 帧保留显示，连续漏检 2 帧以上移除。
    private func stabilize(_ detections: [Detection]) -> [Detection] {
        var matched = Set<Int>()
        for det in detections {
            var bestIdx: Int? = nil
            var bestScore = 0.0
            for (i, track) in tracks.enumerated() where track.classId == det.classId && !matched.contains(i) {
                let overlap = iou(track.box, det.box)
                let dx = Double(track.box.midX - det.box.midX)
                let dy = Double(track.box.midY - det.box.midY)
                let centerDist = (dx * dx + dy * dy).squareRoot()
                let score = overlap > 0.3 ? overlap : (centerDist < 0.12 ? 0.3 - centerDist : 0)
                if score > bestScore { bestScore = score; bestIdx = i }
            }
            if let i = bestIdx {
                tracks[i].box = det.box
                tracks[i].hits += 1
                tracks[i].misses = 0
                tracks[i].last = det
                matched.insert(i)
            } else {
                tracks.append(Track(classId: det.classId, box: det.box, hits: 1, misses: 0, last: det))
                matched.insert(tracks.count - 1)
            }
        }
        for i in tracks.indices where !matched.contains(i) {
            tracks[i].misses += 1
            if tracks[i].misses >= 2 { tracks[i].hits = 0 }
        }
        tracks.removeAll { $0.misses >= 2 }
        return tracks.filter { $0.hits >= requiredHits && $0.misses <= 1 }.map { $0.last }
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
