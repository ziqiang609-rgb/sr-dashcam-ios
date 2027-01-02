import Foundation
import CoreGraphics

/// 距离来源
enum DistanceSource {
    case lidar      // LiDAR sceneDepth 实测（约 6 米内）
    case estimated  // 单目估算

    var label: String {
        switch self {
        case .lidar: return "LiDAR实测"
        case .estimated: return "估算"
        }
    }
}

/// 一次真实检测到的目标（来自摄像头 + YOLOv8n，无任何模拟数据）
struct Detection: Identifiable {
    let id = UUID()
    let classId: Int
    let label: String        // 中文类别
    let confidence: Float
    /// 归一化检测框（相对摄像头画面，左上原点，0...1）
    let box: CGRect
    /// 距离（米）；LiDAR 模式且在有效范围内为实测，否则单目估算
    var distance: Double
    var distanceSource: DistanceSource = .estimated
    /// 相对本车的方位角（弧度，负=左，正=右）
    let azimuth: Double

    /// SR 俯视图坐标：x 横向（米，右为正），y 纵向（米，前为正）
    var srPoint: (x: Double, y: Double) {
        (x: sin(azimuth) * distance, y: cos(azimuth) * distance)
    }

    /// 是否在本车道内（横向偏移小于约 1.8m）
    var inOwnLane: Bool { abs(srPoint.x) < 1.8 }

    /// AR 标签用类型名（2.5，如「轿车·19km/h·20m」）；与 label 同源，
    /// 仅汽车在标签里称轿车。无通用交通标识识别，不会出现标识类标签。
    var arLabel: String {
        switch classId {
        case 2: return "轿车"
        default: return label
        }
    }

    /// 是否车辆类（汽车/摩托/公交/货车）
    var isVehicle: Bool { [2, 3, 5, 7].contains(classId) }

    enum Threat { case normal, warn, danger }
    var threat: Threat {
        guard inOwnLane else { return .normal }
        if distance < 10 { return .danger }
        if distance < 20 { return .warn }
        return .normal
    }
}

/// 一条拟合出的车道线（归一化图像坐标，左上原点，x 为 0...1）。
/// nearX = 近端（图像底部 y=1.0 处）的 x，farX = 远端（y=0.45 处）的 x；
/// confidence 为拟合内点占比换算的 0...1 置信度（经典 CV 估计，非模型概率）。
struct LaneLine: Equatable {
    let nearX: Double
    let farX: Double
    let confidence: Double
}

/// 一帧的车道线检测结果。检不出就是 nil，不填充假线；
/// 界面与发送模式都按 left/right 是否为 nil 如实呈现。
struct LaneLines: Equatable {
    var left: LaneLine?
    var right: LaneLine?

    static let none = LaneLines(left: nil, right: nil)

    var isEmpty: Bool { left == nil && right == nil }

    /// 界面状态文案：未检出 / 单侧（左或右）/ 已识别
    var statusText: String {
        switch (left != nil, right != nil) {
        case (true, true): return "车道线已识别"
        case (true, false): return "车道线单侧（左）"
        case (false, true): return "车道线单侧（右）"
        case (false, false): return "车道线未检出"
        }
    }
}

/// COCO 类别中我们关心的交通目标
enum TrafficClass {
    static let names: [Int: String] = [
        0: "行人",
        1: "自行车",
        2: "汽车",
        3: "摩托车",
        5: "公交车",
        7: "货车",
        9: "交通灯"
    ]
    /// 各类别典型真实高度（米），用于单目距离估算
    static let realHeight: [Int: Double] = [
        0: 1.7, 1: 1.1, 2: 1.5, 3: 1.4, 5: 3.0, 7: 3.2, 9: 0.9
    ]
}

/// 一段行车记录
struct Clip: Identifiable, Codable {
    var id: String          // 文件名（不含扩展名）
    var fileName: String
    var createdAt: Date
    var duration: Double    // 秒
    var locked: Bool
    var sizeBytes: Int64

    var url: URL { ClipStore.directory.appendingPathComponent(fileName) }
}

enum ClipStore {
    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var indexURL: URL { directory.appendingPathComponent("index.json") }

    static func load() -> [Clip] {
        guard let data = try? Data(contentsOf: indexURL),
              let clips = try? JSONDecoder().decode([Clip].self, from: data) else { return [] }
        // 过滤掉文件已不存在的记录
        return clips.filter { FileManager.default.fileExists(atPath: $0.url.path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    static func save(_ clips: [Clip]) {
        if let data = try? JSONEncoder().encode(clips) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}
