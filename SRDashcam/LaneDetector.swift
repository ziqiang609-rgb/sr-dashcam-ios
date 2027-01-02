import Foundation
import CoreVideo

/// 经典 CV 车道线检测（2.3 新增，无模型、无模拟数据）。
///
/// 流程：BGRA 帧降采样到宽 160 的灰度图 → 在下半画面 ROI（y 0.48...0.97）
/// 逐行扫描「比左右邻域明显更亮」的峰值点（车道标线通常是亮线）→
/// 左右半区分别做斜率/截距投票（x = a·y + b）找主导直线 → 内点最小二乘重拟合 →
/// 几何校验（斜率方向、近/远端 x 范围、双线间距与消失点居中程度）。
/// 校验不过就返回 nil，绝不画假线；界面如实显示未检出/单侧/已识别。
///
/// 已知局限：夜间弱光、标线磨损/被遮挡、弯道（直线拟合）、强反光路面、
/// 前车占满车道时容易检不出或只检出单侧——这是如实状态，不是故障。
/// 本类只在自己的串行队列上被调用（见 Detector），内部状态无需加锁。
final class LaneDetector {
    /// 降采样宽度（像素）；高度按帧宽高比推算（2.5 横屏 1280x720 → 160x90）
    private let targetWidth = 160
    /// ROI 纵向范围（归一化 y）：远端取 0.45 与 LaneLine.farX 定义一致
    private let roiTopY = 0.48
    private let roiBottomY = 0.97
    /// 峰值亮度门槛：比左右 3px 邻域亮至少这么多（灰度 0...255）
    private let peakDelta: Float = 16
    private let peakMinBrightness: Float = 85

    /// 上一帧结果，用于时序平滑；连续漏检超过 1 帧即清空（不长期挂假线）
    private var previous: LaneLines = .none
    private var missStreak = 0

    /// 处理一帧 BGRA pixel buffer，返回车道线结果（可能两侧都为 nil）。
    /// 非 BGRA 格式直接返回空结果，不猜测像素布局。
    func process(pixelBuffer: CVPixelBuffer) -> LaneLines {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              let gray = downsampledGray(pixelBuffer) else {
            return registerMiss()
        }
        let points = scanPeakPoints(gray: gray.pixels, width: gray.width, height: gray.height)
        var left = fitSide(points: points.left, isLeft: true)
        var right = fitSide(points: points.right, isLeft: false)
        // 双线几何校验：间距与消失点不合理时，丢掉置信度低的那一侧（保留单侧真实结果）
        if let l = left, let r = right, !pairIsPlausible(left: l, right: r) {
            if l.confidence >= r.confidence { right = nil } else { left = nil }
        }
        let raw = LaneLines(left: left, right: right)
        if raw.isEmpty { return registerMiss() }
        missStreak = 0
        let smoothed = LaneLines(left: smoothed(raw.left, previous: previous.left),
                                 right: smoothed(raw.right, previous: previous.right))
        previous = smoothed
        return smoothed
    }

    /// 漏检处理：只容忍 1 帧（约 250ms）短暂丢失，之后如实清空
    private func registerMiss() -> LaneLines {
        missStreak += 1
        if missStreak > 1 {
            previous = .none
            return .none
        }
        return previous
    }

    /// 与上一帧同侧结果做指数平滑，抑制抖动；跳变过大视为新线直接采用
    private func smoothed(_ line: LaneLine?, previous: LaneLine?) -> LaneLine? {
        guard let line else { return nil }
        guard let previous, abs(line.nearX - previous.nearX) < 0.12 else { return line }
        let alpha = 0.55
        return LaneLine(
            nearX: previous.nearX + (line.nearX - previous.nearX) * alpha,
            farX: previous.farX + (line.farX - previous.farX) * alpha,
            confidence: line.confidence)
    }

    // MARK: - 降采样灰度

    private func downsampledGray(_ buffer: CVPixelBuffer)
        -> (pixels: [Float], width: Int, height: Int)? {
        let srcW = CVPixelBufferGetWidth(buffer)
        let srcH = CVPixelBufferGetHeight(buffer)
        guard srcW > 0, srcH > 0 else { return nil }
        let dstW = targetWidth
        let dstH = max(60, Int((Double(targetWidth) * Double(srcH) / Double(srcW)).rounded()))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var pixels = [Float](repeating: 0, count: dstW * dstH)
        for dy in 0..<dstH {
            let sy = min(srcH - 1, dy * srcH / dstH)
            let rowOffset = sy * bytesPerRow
            for dx in 0..<dstW {
                let sx = min(srcW - 1, dx * srcW / dstW)
                let offset = rowOffset + sx * 4  // BGRA
                let b = Float(bytes[offset])
                let g = Float(bytes[offset + 1])
                let r = Float(bytes[offset + 2])
                pixels[dy * dstW + dx] = 0.114 * b + 0.587 * g + 0.299 * r
            }
        }
        return (pixels, dstW, dstH)
    }

    // MARK: - 逐行峰值扫描

    private struct Point { let x: Double; let y: Double }  // 归一化坐标

    /// 每隔约 0.02 的 y 扫一行，收集亮峰点，按画面中线分左右。
    /// 每行每侧最多保留最强的 3 个峰，压制车辆/路沿等大面积亮区的干扰。
    private func scanPeakPoints(gray: [Float], width: Int, height: Int)
        -> (left: [Point], right: [Point]) {
        var left: [Point] = []
        var right: [Point] = []
        let rowStep = max(2, height / 60)
        let topRow = Int(roiTopY * Double(height))
        let bottomRow = Int(roiBottomY * Double(height))
        var row = topRow
        while row <= bottomRow {
            let yNorm = Double(row) / Double(height)
            var rowPeaks: [(x: Int, strength: Float)] = []
            let base = row * width
            var x = 4
            while x < width - 4 {
                let v = gray[base + x]
                if v >= peakMinBrightness,
                   v - gray[base + x - 3] >= peakDelta,
                   v - gray[base + x + 3] >= peakDelta,
                   v >= gray[base + x - 1], v >= gray[base + x + 1] {
                    let strength = v - max(gray[base + x - 3], gray[base + x + 3])
                    rowPeaks.append((x: x, strength: strength))
                    x += 4  // 同一标线宽度内只取一个峰
                } else {
                    x += 1
                }
            }
            let leftPeaks = rowPeaks.filter { $0.x < width / 2 }
                .sorted { $0.strength > $1.strength }.prefix(3)
            let rightPeaks = rowPeaks.filter { $0.x >= width / 2 }
                .sorted { $0.strength > $1.strength }.prefix(3)
            for peak in leftPeaks {
                left.append(Point(x: Double(peak.x) / Double(width), y: yNorm))
            }
            for peak in rightPeaks {
                right.append(Point(x: Double(peak.x) / Double(width), y: yNorm))
            }
            row += rowStep
        }
        return (left, right)
    }

    // MARK: - 直线投票 + 重拟合

    /// 对一侧候选点拟合 x = a·y + b。
    /// 左线近端在左、远端靠中 → a<0；右线 a>0。斜率范围与几何范围校验见下。
    private func fitSide(points: [Point], isLeft: Bool) -> LaneLine? {
        guard points.count >= 8 else { return nil }
        // 投票：a 步长 0.05、b 步长 0.02，统计容差 0.02 内的点数。
        // 2.5 横屏水平视野更宽，近端线更靠画面边缘，斜率量级比竖屏大，放宽到 1.50。
        let slopeRange: [Double] = isLeft
            ? stride(from: -1.50, through: -0.08, by: 0.05).map { $0 }
            : stride(from: 0.08, through: 1.50, by: 0.05).map { $0 }
        var best: (a: Double, b: Double, votes: Int)?
        for a in slopeRange {
            // 对该斜率，统计 b = x - a·y 的直方图
            var bins: [Int: Int] = [:]
            for p in points {
                let bin = Int(((p.x - a * p.y) / 0.02).rounded())
                bins[bin, default: 0] += 1
            }
            for (bin, votes) in bins {
                if votes > (best?.votes ?? 0) {
                    best = (a: a, b: Double(bin) * 0.02, votes: votes)
                }
            }
        }
        guard let best, best.votes >= 7 else { return nil }
        // 内点最小二乘重拟合（x 对 y 回归）
        let inliers = points.filter { abs($0.x - (best.a * $0.y + best.b)) < 0.018 }
        guard inliers.count >= 7 else { return nil }
        // 内点需跨足够纵向范围，避免一小段亮边冒充车道线
        let ys = inliers.map { $0.y }
        guard let minY = ys.min(), let maxY = ys.max(), maxY - minY >= 0.22 else { return nil }
        let n = Double(inliers.count)
        let meanY = ys.reduce(0, +) / n
        let meanX = inliers.map { $0.x }.reduce(0, +) / n
        var numerator = 0.0
        var denominator = 0.0
        for p in inliers {
            numerator += (p.y - meanY) * (p.x - meanX)
            denominator += (p.y - meanY) * (p.y - meanY)
        }
        guard denominator > 0.0001 else { return nil }
        let a = numerator / denominator
        let b = meanX - a * meanY
        // 斜率方向与量级校验（重拟合后仍须成立）
        if isLeft { guard a < -0.05, a > -1.65 else { return nil } }
        else { guard a > 0.05, a < 1.65 else { return nil } }
        let nearX = a * 1.0 + b        // y=1.0（图像底部）
        let farX = a * 0.45 + b        // y=0.45（远端）
        // 近/远端位置校验：左线应在左半区、右线在右半区，远端向中收拢
        // 横屏近端线可贴近甚至略出画面左右缘，故 nearX 范围比竖屏放宽
        if isLeft {
            guard nearX > -0.15, nearX < 0.50, farX > 0.05, farX < 0.54 else { return nil }
        } else {
            guard nearX > 0.50, nearX < 1.15, farX > 0.46, farX < 0.95 else { return nil }
        }
        // 置信度：内点数相对扫描行数（约 25 行）的占比，封顶 0.95
        let confidence = min(0.95, Double(inliers.count) / 25.0)
        return LaneLine(nearX: nearX, farX: farX, confidence: confidence)
    }

    /// 双线组合校验：近端间距、远端间距、消失点（远端中点）偏离画面中心程度
    private func pairIsPlausible(left: LaneLine, right: LaneLine) -> Bool {
        let nearGap = right.nearX - left.nearX
        let farGap = right.farX - left.farX
        let farCenter = (left.farX + right.farX) / 2
        return nearGap > 0.30 && nearGap < 1.32
            && farGap > 0.02 && farGap < 0.55
            && abs(farCenter - 0.5) < 0.20
    }
}
