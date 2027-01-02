import Foundation
import Combine

/// 车机发送模式（2.3 新增）：手机做感知，把感知帧推送到可配置服务器，
/// 车机浏览器打开对应页面输入配对码即可显示 SR 界面（手机算力、车机显示）。
///
/// 协议（与网页端 artifact 的 pushframe schema 对齐）：
/// - POST {base}/startsession {} → {code, token}
/// - POST {base}/pushframe {code, token, frame}，约每 400ms 一帧
/// - POST {base}/stopsession {code, token}
/// frame = {ts: 毫秒整数, speedKmh: number|null, model: string,
///          inferMs: number|null,
///          objects: [{cls, score, lat, fwd, dist}],
///          lane: {left: {m, b, conf}|null, right: {...}|null}|null}
///
/// base 地址由用户在界面设置里填写并存 UserDefaults；未配置时不发送、
/// 界面如实提示。推送在后台串行队列 + URLSession 上进行，不阻塞检测与录制；
/// 失败状态如实显示，会话失效（4xx）自动停止，不无限重试。
final class FrameSender: ObservableObject {
    /// 服务器 base 地址（如 http://192.168.1.10:8080）；空 = 未配置
    @Published var baseURLString: String {
        didSet { UserDefaults.standard.set(baseURLString, forKey: Self.baseURLKey) }
    }
    @Published private(set) var isSending = false
    /// 配对码（startsession 返回，界面大字显示给车机端输入）
    @Published private(set) var pairingCode: String?
    /// 发送状态文案（未配置/连接中/发送中/失败原因），界面如实显示
    @Published private(set) var statusText = "未开启"
    /// 已成功推送的帧数（界面显示，验证链路是否真的在走）
    @Published private(set) var sentFrames = 0

    private static let baseURLKey = "sender.baseURL"
    /// 默认 base 地址：暂无公开地址，留空待用户填写（父任务确认真实地址后改这里）
    private static let defaultBaseURL = ""

    /// 一帧感知快照（界面层喂入，发送队列按节流取最新一份）
    struct Snapshot {
        var speedKmh: Double?
        var modelName: String
        var inferenceMs: Double?
        var detections: [Detection]
        var lanes: LaneLines
    }

    private let queue = DispatchQueue(label: "sender.queue", qos: .utility)
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()
    private var timer: DispatchSourceTimer?
    private var code: String?
    /// code 的原始 JSON 值（字符串或数字），回传时原样发送，避免类型对不上
    private var codeValue: Any?
    private var token: String?
    /// 会话代次（只在 sender.queue 上读写）：停止后快速重启时，旧回调不干扰新会话
    private var generation = 0
    private var latest: Snapshot?
    private var pushInFlight = false
    /// 发送开关的队列侧镜像（只在 sender.queue 上读写，避免与主线程 @Published 竞争）
    private var active = false
    private var consecutiveFailures = 0
    /// 推送节流：约 400ms 一帧
    private let pushInterval: TimeInterval = 0.4

    init() {
        baseURLString = UserDefaults.standard.string(forKey: Self.baseURLKey)
            ?? Self.defaultBaseURL
        if baseURLString.trimmingCharacters(in: .whitespaces).isEmpty {
            statusText = "未配置服务器地址"
        }
    }

    var isConfigured: Bool { normalizedBaseURL() != nil }

    /// 界面层持续喂入最新感知快照（主线程调用，内部只做加锁式赋值）
    func update(snapshot: Snapshot) {
        queue.async { [weak self] in self?.latest = snapshot }
    }

    // MARK: - 开关

    func start() {
        guard !isSending else { return }
        guard let base = normalizedBaseURL() else {
            statusText = "未配置服务器地址，请先在设置里填写"
            return
        }
        isSending = true
        sentFrames = 0
        statusText = "正在连接服务器…"
        queue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.active = true
            self.consecutiveFailures = 0
            self.requestSession(base: base, generation: self.generation)
        }
    }

    func stop() {
        guard isSending else { return }
        isSending = false
        statusText = "已停止"
        let base = normalizedBaseURL()
        queue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.active = false
            self.timer?.cancel()
            self.timer = nil
            if let base, let token = self.token, self.code != nil {
                self.post(base: base, path: "stopsession",
                          body: ["code": self.codeValue ?? self.code ?? "",
                                 "token": token]) { _, _ in }
            }
            self.code = nil
            self.codeValue = nil
            self.token = nil
            DispatchQueue.main.async { self.pairingCode = nil }
        }
    }

    // MARK: - 会话与推送（sender.queue）

    private func requestSession(base: URL, generation gen: Int) {
        post(base: base, path: "startsession", body: [:]) { [weak self] json, errorText in
            guard let self else { return }
            // 回调在 URLSession 队列，切回发送队列处理状态
            self.queue.async {
                guard self.active, gen == self.generation else { return }
                if let errorText {
                    self.failAndStop("连接失败：\(errorText)")
                    return
                }
                guard let json,
                      let token = json["token"] as? String, !token.isEmpty,
                      let code = Self.codeString(json["code"]) else {
                    self.failAndStop("服务器返回缺少 code/token")
                    return
                }
                self.code = code
                self.codeValue = json["code"]
                self.token = token
                DispatchQueue.main.async {
                    self.pairingCode = code
                    self.statusText = "发送中 · 车机输入配对码"
                }
                self.startTimer(base: base, generation: gen)
            }
        }
    }

    /// code 可能是字符串或数字，统一转成界面显示/回传用的字符串
    private static func codeString(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private func startTimer(base: URL, generation gen: Int) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pushInterval, repeating: pushInterval)
        timer.setEventHandler { [weak self] in
            self?.pushLatest(base: base, generation: gen)
        }
        timer.resume()
        self.timer = timer
    }

    private func pushLatest(base: URL, generation gen: Int) {
        guard active, gen == generation, !pushInFlight,
              code != nil, let token else { return }
        let snapshot = latest ?? Snapshot(speedKmh: nil, modelName: "",
                                          inferenceMs: nil, detections: [],
                                          lanes: .none)
        pushInFlight = true
        let body: [String: Any] = [
            "code": codeValue ?? code ?? "",
            "token": token,
            "frame": Self.framePayload(snapshot: snapshot)
        ]
        post(base: base, path: "pushframe", body: body) { [weak self] _, errorText in
            guard let self else { return }
            self.queue.async {
                self.pushInFlight = false
                guard self.active, gen == self.generation else { return }
                if let errorText {
                    self.consecutiveFailures += 1
                    // 4xx 多为会话失效/配对码过期，停下来如实报错，不无限重试
                    if errorText.hasPrefix("HTTP 4") {
                        self.failAndStop("发送失败：\(errorText)（会话可能已失效）")
                    } else {
                        let failures = self.consecutiveFailures
                        DispatchQueue.main.async {
                            self.statusText = "发送失败（\(failures) 次）：\(errorText)，重试中…"
                        }
                    }
                } else {
                    self.consecutiveFailures = 0
                    DispatchQueue.main.async {
                        self.sentFrames += 1
                        self.statusText = "发送中 · 已推 \(self.sentFrames) 帧"
                    }
                }
            }
        }
    }

    /// 失败收尾：在发送队列上调用
    private func failAndStop(_ message: String) {
        generation += 1
        active = false
        timer?.cancel()
        timer = nil
        code = nil
        codeValue = nil
        token = nil
        DispatchQueue.main.async { [weak self] in
            self?.isSending = false
            self?.pairingCode = nil
            self?.statusText = message
        }
    }

    // MARK: - HTTP

    /// POST JSON，回调 (解析出的 JSON 对象, 错误文案)；两者必居其一
    private func post(base: URL, path: String, body: [String: Any],
                      completion: @escaping ([String: Any]?, String?) -> Void) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: request) { data, response, error in
            if let error {
                completion(nil, error.localizedDescription)
                return
            }
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                completion(nil, "HTTP \(http.statusCode)")
                return
            }
            var json: [String: Any]?
            if let data, !data.isEmpty {
                json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
            completion(json ?? [:], nil)
        }.resume()
    }

    /// 校验并规范化 base 地址：须为 http/https 且带 host，去掉末尾斜杠
    private func normalizedBaseURL() -> URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        var text = trimmed
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text)
    }

    // MARK: - frame 载荷（与网页端 schema 对齐）

    private static func framePayload(snapshot: Snapshot) -> [String: Any] {
        let objects: [[String: Any]] = snapshot.detections.map { det in
            let point = det.srPoint
            return [
                "cls": className(forClassId: det.classId),
                "score": clamp(Double(det.confidence), 0, 1),
                "lat": clamp(point.x, -30, 30),       // 横向米（右为正）
                "fwd": clamp(point.y, -10, 90),       // 纵向米（前为正）
                "dist": clamp(det.distance, 0, 120)
            ]
        }
        var frame: [String: Any] = [
            "ts": Int(Date().timeIntervalSince1970 * 1000),
            "model": snapshot.modelName,
            "objects": objects
        ]
        frame["speedKmh"] = snapshot.speedKmh.map { clamp($0, 0, 300) } ?? NSNull()
        frame["inferMs"] = snapshot.inferenceMs.map { clamp($0, 0, 10_000) } ?? NSNull()
        if snapshot.lanes.isEmpty {
            frame["lane"] = NSNull()
        } else {
            var lane: [String: Any] = [:]
            lane["left"] = snapshot.lanes.left.map { lanePayload($0) } ?? NSNull()
            lane["right"] = snapshot.lanes.right.map { lanePayload($0) } ?? NSNull()
            frame["lane"] = lane
        }
        return frame
    }

    /// 车道线换算成网页端拟合形式 x = m·y + b。
    /// 【未验证】假设网页端坐标为横屏 1280x720 图像像素、y 为图像行（上 0 下 720）：
    /// 近端点 (nearX·1280, 720)、远端点 (farX·1280, 0.45·720=324) 两点定直线。
    /// 若网页端实际图像高/原点不同，只需改这里的 imageW/imageH 两个常数。
    private static func lanePayload(_ line: LaneLine) -> [String: Any] {
        let imageW = 1280.0
        let imageH = 720.0
        let nearY = imageH
        let farY = 0.45 * imageH
        let m = (line.nearX - line.farX) * imageW / (nearY - farY)
        let b = line.nearX * imageW - m * nearY
        return [
            "m": clamp(m, -3, 3),
            "b": clamp(b, -1280, 2560),
            "conf": clamp(line.confidence, 0, 1)
        ]
    }

    /// COCO classId → 网页端 cls 字符串（train/stop sign 本端未检测，不会出现）
    private static func className(forClassId classId: Int) -> String {
        switch classId {
        case 0: return "person"
        case 1: return "bicycle"
        case 2: return "car"
        case 3: return "motorcycle"
        case 5: return "bus"
        case 7: return "truck"
        case 9: return "traffic light"
        default: return "car"
        }
    }

    private static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        // NaN/无穷会让 JSONSerialization 失败，统一落到区间内
        guard value.isFinite else { return min(max(0, low), high) }
        return min(max(value, low), high)
    }
}
