import SwiftUI

/// SR 俯视图：只画真实检测到的目标，无模拟数据
struct SRView: View {
    let detections: [Detection]
    /// 显示范围（米，前方）
    var range: Double = 50

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            // 本车位置：水平居中，垂直靠下 85%
            let ego = CGPoint(x: size.width / 2, y: size.height * 0.85)
            let pxPerMeter = (size.height * 0.8) / CGFloat(range)
            Canvas { ctx, _ in
                // 距离圈 10/20/30/40/50m
                for d in stride(from: 10.0, through: range, by: 10.0) {
                    let r = CGFloat(d) * pxPerMeter
                    let rect = CGRect(x: ego.x - r, y: ego.y - r, width: r * 2, height: r * 2)
                    ctx.stroke(Path(ellipseIn: rect),
                               with: .color(.white.opacity(0.12)), lineWidth: 1)
                    ctx.draw(Text("\(Int(d))m").font(.system(size: 9)).foregroundColor(.white.opacity(0.4)),
                             at: CGPoint(x: ego.x + r * 0.72, y: ego.y - r * 0.72))
                }
                // 车道参考线（本车道宽约 3.6m，两侧车道）
                for laneX in [-5.4, -1.8, 1.8, 5.4] {
                    let x = ego.x + CGFloat(laneX) * pxPerMeter
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: ego.y + 30))
                    path.addLine(to: CGPoint(x: x, y: ego.y - CGFloat(range) * pxPerMeter))
                    ctx.stroke(path, with: .color(.white.opacity(laneX == -1.8 || laneX == 1.8 ? 0.35 : 0.15)),
                               style: StrokeStyle(lineWidth: 1.5, dash: [8, 6]))
                }
                // 真实检测目标
                for det in detections {
                    let p = det.srPoint
                    guard p.y > -5, p.y < range + 5 else { continue }
                    let cx = ego.x + CGFloat(p.x) * pxPerMeter
                    let cy = ego.y - CGFloat(p.y) * pxPerMeter
                    let w: CGFloat = det.classId == 0 ? 14 : 30
                    let h: CGFloat = det.classId == 0 ? 14 : 44
                    let rect = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
                    let color: Color = det.threat == .danger ? .red
                        : det.threat == .warn ? .yellow : .cyan
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 5),
                             with: .color(color.opacity(0.85)))
                    ctx.draw(Text(det.distanceSource == .lidar
                                  ? "\(det.label) \(String(format: "%.1f", det.distance))m·LiDAR"
                                  : "\(det.label) \(Int(det.distance))m·估算")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white),
                             at: CGPoint(x: cx, y: cy - h / 2 - 10))
                }
                // 本车
                let egoRect = CGRect(x: ego.x - 17, y: ego.y - 26, width: 34, height: 52)
                ctx.fill(Path(roundedRect: egoRect, cornerRadius: 8),
                         with: .color(.white))
                ctx.fill(Path(roundedRect: CGRect(x: ego.x - 13, y: ego.y - 14, width: 26, height: 20),
                              cornerRadius: 4),
                         with: .color(.black.opacity(0.75)))
            }
            .background(
                LinearGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.12),
                                        Color(red: 0.02, green: 0.03, blue: 0.06)],
                               startPoint: .top, endPoint: .bottom)
            )
        }
    }
}
