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

    enum Threat { case normal, warn, danger }
    var threat: Threat {
        guard inOwnLane else { return .normal }
        if distance < 10 { return .danger }
        if distance < 20 { return .warn }
        return .normal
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
