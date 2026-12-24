import Foundation
import AVFoundation
import AudioToolbox

/// 前车过近预警等级
enum CollisionAlertLevel: Int, Comparable {
    case none = 0
    case warn = 1   // 黄：跟车偏近
    case danger = 2 // 红：过近 / TTC 太小

    static func < (lhs: CollisionAlertLevel, rhs: CollisionAlertLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 前车过近提示：本车道最近车辆的距离（LiDAR 实测优先，检测里已融合）
/// + 车速时距 + TTC 近似（由相邻帧距离变化估接近速度），分级蜂鸣。
///
/// 防吵规则：
/// - 提示音开关默认开，记忆选择；关掉只保留视觉提醒。
/// - 黄级冷却 2.5 秒一鸣，红级冷却 0.9 秒双鸣；等级升级立即鸣。
/// - 车速 <5 km/h（或无 GPS 车速）不鸣，唯极近（<3m）短鸣一次，
///   需目标离开到 >4.5m 或消失后才重新武装，避免堵车时一直叫。
/// - 这是单目/LiDAR 估算的辅助提醒，不能替代驾驶判断。
final class CollisionAlerter: ObservableObject {
    @Published private(set) var level: CollisionAlertLevel = .none
    /// 本车道最近前车距离（米），无目标为 nil
    @Published private(set) var nearestDistance: Double?
    /// 最近前车距离是否 LiDAR 实测
    @Published private(set) var nearestIsLiDAR = false
    /// 前车速估算（km/h）：自车 GPS 车速 − 距离变化率（接近速度）。
    /// 无本车道前车、无 GPS 车速或距离变化样本不足时为 nil，界面显示 --，不填充猜测值。
    @Published private(set) var frontSpeedKmhEstimate: Double?
    /// 提示音开关（默认开，持久化）
    @Published var soundEnabled: Bool {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: Self.soundKey) }
    }

    private static let soundKey = "collisionAlert.soundEnabled"

    // TTC 跟踪状态
    private var prevDistance: Double?
    private var prevTime: Date?
    private var closingSpeed: Double = 0 // m/s，平滑后的接近速度（正=在接近）
    /// 已采信的距离变化样本数与最近样本时间（前车速估算的有效性门槛）
    private var validClosingSamples = 0
    private var lastClosingSampleAt: Date?

    // 蜂鸣节流状态
    private var lastBeepAt: Date = .distantPast
    private var lastBeepedLevel: CollisionAlertLevel = .none
    private var lowSpeedBeepArmed = true

    private let beeper = Beeper()

    init() {
        // 未设置过时默认开
        if UserDefaults.standard.object(forKey: Self.soundKey) == nil {
            soundEnabled = true
        } else {
            soundEnabled = UserDefaults.standard.bool(forKey: Self.soundKey)
        }
    }

    /// 每帧检测后调用（主线程）。
    /// - Parameters:
    ///   - detections: 当前帧全部检测（距离已融合 LiDAR 实测/估算）
    ///   - speedKmh: GPS 车速，nil 表示无定位（按低速处理，不鸣）
    func evaluate(detections: [Detection], speedKmh: Double?) {
        let now = Date()
        // 本车道前方最近的车辆类目标（汽车/公交/货车/摩托）
        let front = detections
            .filter { [2, 3, 5, 7].contains($0.classId) && $0.inOwnLane && $0.srPoint.y > 0 }
            .min(by: { $0.distance < $1.distance })

        guard let front else {
            level = .none
            nearestDistance = nil
            nearestIsLiDAR = false
            frontSpeedKmhEstimate = nil
            prevDistance = nil
            prevTime = nil
            closingSpeed = 0
            validClosingSamples = 0
            lastClosingSampleAt = nil
            lastBeepedLevel = .none
            lowSpeedBeepArmed = true
            return
        }

        let dist = front.distance
        nearestDistance = dist
        nearestIsLiDAR = front.distanceSource == .lidar

        // TTC 近似：相邻帧距离差 / 时间差，指数平滑抑制估算抖动
        if let prev = prevDistance, let prevT = prevTime {
            let dt = now.timeIntervalSince(prevT)
            if dt > 0.03, dt < 1.0 {
                let instant = (prev - dist) / dt
                // 距离跳变过大（换目标/误检）不采信，且旧接近速度作废、样本重新积累
                if abs(instant) < 25 {
                    closingSpeed = closingSpeed * 0.6 + instant * 0.4
                    validClosingSamples += 1
                    lastClosingSampleAt = now
                } else {
                    closingSpeed = 0
                    validClosingSamples = 0
                    lastClosingSampleAt = nil
                }
            }
        }
        prevDistance = dist
        prevTime = now
        let ttc: Double? = closingSpeed > 1.0 ? dist / closingSpeed : nil

        // 前车速估算 = 自车速 − 接近速度。样本不足（<4 个采信样本）、样本过期
        // 或无 GPS 车速时不估算（nil → 界面 --）；结果明显不合理同样不显示。
        if let speedKmh, validClosingSamples >= 4,
           let lastSample = lastClosingSampleAt,
           now.timeIntervalSince(lastSample) < 1.5 {
            let estimate = speedKmh - closingSpeed * 3.6
            frontSpeedKmhEstimate = (estimate >= -5 && estimate <= speedKmh + 60)
                ? max(estimate, 0) : nil
        } else {
            frontSpeedKmhEstimate = nil
        }

        // 分级：车速时距与 TTC 取更严的一档
        let v = max(speedKmh ?? 0, 0) / 3.6 // m/s
        let warnDist = max(8.0, v * 1.2)    // 约 1.2 秒时距
        let dangerDist = max(4.5, v * 0.6)  // 约 0.6 秒时距
        var newLevel: CollisionAlertLevel = .none
        if dist < warnDist { newLevel = .warn }
        if dist < dangerDist { newLevel = .danger }
        if let ttc {
            if ttc < 3.0 { newLevel = max(newLevel, .warn) }
            if ttc < 1.8 { newLevel = .danger }
        }
        level = newLevel

        guard soundEnabled, newLevel != .none else {
            if newLevel == .none { lastBeepedLevel = .none }
            return
        }

        let lowSpeed = (speedKmh ?? 0) < 5
        if lowSpeed {
            // 低速/无车速：仅极近短鸣一次，离开后重新武装
            if dist > 4.5 { lowSpeedBeepArmed = true }
            if dist < 3.0, lowSpeedBeepArmed {
                beeper.beep(frequency: 1320, duration: 0.12, count: 1)
                lowSpeedBeepArmed = false
                lastBeepAt = now
            }
            return
        }
        lowSpeedBeepArmed = true

        // 升级立即鸣；同级按冷却间隔重复鸣
        let cooldown: TimeInterval = newLevel == .danger ? 0.9 : 2.5
        let escalated = newLevel > lastBeepedLevel
        if escalated || now.timeIntervalSince(lastBeepAt) >= cooldown {
            if newLevel == .danger {
                beeper.beep(frequency: 1320, duration: 0.14, count: 2)
            } else {
                beeper.beep(frequency: 880, duration: 0.16, count: 1)
            }
            lastBeepAt = now
            lastBeepedLevel = newLevel
        }
    }
}

/// 用 AVAudioEngine 合成正弦蜂鸣（带淡入淡出包络防爆音），失败时回退系统音。
private final class Beeper {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var sessionConfigured = false

    func beep(frequency: Double, duration: Double, count: Int) {
        if !play(frequency: frequency, duration: duration, count: count) {
            AudioServicesPlaySystemSound(1057) // 系统提示音兜底
        }
    }

    private func play(frequency: Double, duration: Double, count: Int) -> Bool {
        do {
            if !sessionConfigured {
                // 播放类会话：静音开关下也能响；与其它音频混音并压低其音量。
                // 录制不含音频，不占用麦克风。
                try AVAudioSession.sharedInstance().setCategory(
                    .playback, mode: .default, options: [.mixWithOthers, .duckOthers])
                try AVAudioSession.sharedInstance().setActive(true)
                sessionConfigured = true
            }
            if engine == nil {
                let eng = AVAudioEngine()
                let node = AVAudioPlayerNode()
                eng.attach(node)
                eng.connect(node, to: eng.mainMixerNode, format: nil)
                engine = eng
                player = node
            }
            guard let engine, let player else { return false }
            if !engine.isRunning { try engine.start() }
            if !player.isPlaying { player.play() }

            let sampleRate = 44100.0
            let gap = 0.07
            let total = duration * Double(count) + gap * Double(max(count - 1, 0))
            let frames = AVAudioFrameCount(total * sampleRate)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let channel = buffer.floatChannelData?[0] else { return false }
            buffer.frameLength = frames
            for i in 0..<Int(frames) {
                let t = Double(i) / sampleRate
                let cycle = duration + gap
                let inCycle = t.truncatingRemainder(dividingBy: cycle)
                guard inCycle < duration else { channel[i] = 0; continue }
                // 10ms 淡入淡出包络
                let fade = min(inCycle / 0.01, (duration - inCycle) / 0.01, 1.0)
                channel[i] = Float(sin(2 * Double.pi * frequency * t) * 0.55 * max(fade, 0))
            }
            player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
            return true
        } catch {
            return false
        }
    }
}
