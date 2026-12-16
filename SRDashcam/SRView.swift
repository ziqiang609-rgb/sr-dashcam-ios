import SwiftUI
import Foundation

/// SR 俯视图（小鹏 SR 风格）：深蓝地面 + 俯视轿车造型。
/// 只画真实检测到的目标（LiDAR 实测/单目估算距离），无模拟车辆。
struct SRView: View {
    let detections: [Detection]
    /// GPS 车速（km/h），nil = 无定位（地面不滚动）
    var speedKmh: Double? = nil
    /// 前车过近预警等级（红级时 SR 红闪）
    var alertLevel: CollisionAlertLevel = .none
    /// 显示范围（米，前方）
    var range: Double = 40

    /// 地面已滚动距离（米），按真实车速积分；静止时不增长
    @State private var scrollMeters: Double = 0
    /// 动感时钟（秒），驱动自车浮动与红闪
    @State private var clock: Double = 0
    @State private var lastTick: Date?
    private let ticker = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let pxPerMeter = (size.height * 0.76) / CGFloat(range)
            // 自车动感：行驶中轻微上下浮动 + 横向微摆，幅度随车速增长，静止归零
            let speedFactor = min(max((speedKmh ?? 0) / 40.0, 0), 1)
            let bob = CGFloat(sin(clock * 7.0)) * 1.6 * CGFloat(speedFactor)
            let sway = CGFloat(sin(clock * 2.3)) * 0.9 * CGFloat(speedFactor)
            // 本车位置：水平居中，垂直靠下
            let ego = CGPoint(x: size.width / 2 + sway, y: size.height * 0.80 + bob)
            Canvas { ctx, canvasSize in
                drawGround(ctx: ctx, size: canvasSize, ego: ego, pxPerMeter: pxPerMeter)
                drawLaneLines(ctx: ctx, size: canvasSize, ego: ego, pxPerMeter: pxPerMeter)
                // 真实检测目标（远的先画，近的压在上面）
                for det in detections.sorted(by: { $0.distance > $1.distance }) {
                    drawDetection(ctx: ctx, det: det, ego: ego, pxPerMeter: pxPerMeter)
                }
                // 本车：黑色俯视轿车（红级预警时带红光晕）
                let egoW = max(1.9 * pxPerMeter, 40)
                if alertLevel == .danger {
                    let pulse = 0.35 + 0.30 * sin(clock * 10.0)
                    drawThreatGlow(ctx: ctx, center: ego, width: egoW, length: egoW * 2.45,
                                   color: Color.red.opacity(pulse))
                }
                drawCar(ctx: ctx, center: ego, width: egoW, length: egoW * 2.45,
                        body: Color(red: 0.08, green: 0.09, blue: 0.11),
                        glass: Color(red: 0.02, green: 0.03, blue: 0.05),
                        isEgo: true)
                // 红级预警：SR 边缘红闪
                if alertLevel == .danger {
                    let alpha = 0.45 + 0.40 * sin(clock * 10.0)
                    ctx.stroke(Path(CGRect(x: 3, y: 3,
                                           width: canvasSize.width - 6,
                                           height: canvasSize.height - 6)),
                               with: .color(Color.red.opacity(alpha)), lineWidth: 6)
                } else if alertLevel == .warn {
                    ctx.stroke(Path(CGRect(x: 2, y: 2,
                                           width: canvasSize.width - 4,
                                           height: canvasSize.height - 4)),
                               with: .color(Color(red: 1, green: 0.8, blue: 0.1).opacity(0.55)),
                               lineWidth: 3)
                }
            }
        }
        .onReceive(ticker) { now in
            defer { lastTick = now }
            guard let last = lastTick else { return }
            let dt = min(now.timeIntervalSince(last), 0.1)
            guard dt > 0 else { return }
            clock += dt
            // 地面滚动速度 = 真实车速；无定位/静止不滚
            if let speedKmh, speedKmh > 0.5 {
                scrollMeters += speedKmh / 3.6 * dt
            }
        }
    }

    // MARK: - 地面与车道线

    private func drawGround(ctx: GraphicsContext, size: CGSize, ego: CGPoint, pxPerMeter: CGFloat) {
        // 深蓝渐变地面（中心亮、边缘深，仿小鹏 SR）
        let bg = Path(CGRect(origin: .zero, size: size))
        ctx.fill(bg, with: .radialGradient(
            Gradient(colors: [Color(red: 0.13, green: 0.32, blue: 0.85),
                              Color(red: 0.05, green: 0.16, blue: 0.62),
                              Color(red: 0.02, green: 0.08, blue: 0.42)]),
            center: CGPoint(x: ego.x, y: ego.y - size.height * 0.25),
            startRadius: 10, endRadius: max(size.width, size.height) * 0.95))
        // 地面横向参考带（每 10 米一条，随车速向后滚动，营造行驶感）
        let bandSpacing = 10.0 * Double(pxPerMeter)
        if bandSpacing > 1 {
            let offset = CGFloat(scrollMeters.truncatingRemainder(dividingBy: 10.0)) * pxPerMeter
            var y = ego.y - CGFloat(range) * pxPerMeter + offset
            while y < size.height {
                if y > 0 {
                    var band = Path()
                    band.move(to: CGPoint(x: 0, y: y))
                    band.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(band, with: .color(.white.opacity(0.05)), lineWidth: 6)
                }
                y += CGFloat(bandSpacing)
            }
        }
        // 地面细微颗粒（确定性伪随机，随滚动下移并循环，避免每帧闪烁）
        var seed: UInt64 = 88172645463325252
        let scrollPx = CGFloat(scrollMeters) * pxPerMeter
        for _ in 0..<90 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let fx = CGFloat((seed >> 33) % 1000) / 1000
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let fy = CGFloat((seed >> 33) % 1000) / 1000
            let r: CGFloat = 1.1
            let py = (fy * size.height + scrollPx).truncatingRemainder(dividingBy: size.height)
            ctx.fill(Path(ellipseIn: CGRect(x: fx * size.width, y: py,
                                            width: r, height: r)),
                     with: .color(.white.opacity(0.16)))
        }
        // 距离圈（弱化，只作参考）
        for d in stride(from: 10.0, through: range, by: 10.0) {
            let r = CGFloat(d) * pxPerMeter
            ctx.stroke(Path(ellipseIn: CGRect(x: ego.x - r, y: ego.y - r,
                                              width: r * 2, height: r * 2)),
                       with: .color(.white.opacity(0.07)), lineWidth: 1)
        }
    }

    private func drawLaneLines(ctx: GraphicsContext, size: CGSize, ego: CGPoint, pxPerMeter: CGFloat) {
        let top = -10.0
        let bottom = size.height + 10
        // 虚线相位随滚动距离推进（每周期 24pt），车动线动、车停线停
        let dashPhase = -(CGFloat(scrollMeters) * pxPerMeter)
            .truncatingRemainder(dividingBy: 24)
        func vline(_ metersX: Double, color: Color, width: CGFloat, dash: [CGFloat] = []) {
            let x = ego.x + CGFloat(metersX) * pxPerMeter
            var p = Path()
            p.move(to: CGPoint(x: x, y: top))
            p.addLine(to: CGPoint(x: x, y: bottom))
            ctx.stroke(p, with: .color(color),
                       style: StrokeStyle(lineWidth: width, dash: dash, dashPhase: dashPhase))
        }
        // 实线上的流动刻度（每 6 米一小段亮痕），让实线也有速度感
        func flowTicks(_ metersX: Double) {
            let x = ego.x + CGFloat(metersX) * pxPerMeter
            let spacing = 6.0 * Double(pxPerMeter)
            guard spacing > 1 else { return }
            let offset = CGFloat(scrollMeters.truncatingRemainder(dividingBy: 6.0)) * pxPerMeter
            var y = ego.y - CGFloat(range) * pxPerMeter + offset
            while y < size.height {
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: y))
                tick.addLine(to: CGPoint(x: x, y: y + 10))
                ctx.stroke(tick, with: .color(.white.opacity(0.35)), lineWidth: 3.5)
                y += CGFloat(spacing)
            }
        }
        // 本车道两侧白色实线
        vline(-1.8, color: .white.opacity(0.85), width: 2.5)
        vline(1.8, color: .white.opacity(0.85), width: 2.5)
        // 相邻车道外侧白色虚线
        vline(5.4, color: .white.opacity(0.45), width: 2, dash: [14, 10])
        // 对向车道黄色双线
        let yellow = Color(red: 0.98, green: 0.78, blue: 0.10)
        vline(-3.75, color: yellow.opacity(0.95), width: 2.5)
        vline(-3.45, color: yellow.opacity(0.95), width: 2.5)
        vline(-7.2, color: .white.opacity(0.35), width: 2, dash: [14, 10])
        flowTicks(-1.8)
        flowTicks(1.8)
    }

    // MARK: - 检测目标

    private func drawDetection(ctx: GraphicsContext, det: Detection, ego: CGPoint, pxPerMeter: CGFloat) {
        let p = det.srPoint
        guard p.y > -6, p.y < range + 6 else { return }
        let center = CGPoint(x: ego.x + CGFloat(p.x) * pxPerMeter,
                             y: ego.y - CGFloat(p.y) * pxPerMeter)
        let threatColor: Color? = det.threat == .danger ? .red
            : det.threat == .warn ? Color(red: 1, green: 0.8, blue: 0.1) : nil

        switch det.classId {
        case 2, 5, 7: // 汽车 / 公交 / 货车：白色俯视轿车（大车更长更宽）
            let baseW: CGFloat = det.classId == 2 ? 1.9 : 2.5
            let ratio: CGFloat = det.classId == 2 ? 2.45 : 3.4
            let w = max(baseW * pxPerMeter, 36)
            if let tc = threatColor {
                drawThreatGlow(ctx: ctx, center: center, width: w, length: w * ratio, color: tc)
            }
            drawCar(ctx: ctx, center: center, width: w, length: w * ratio,
                    body: Color(red: 0.96, green: 0.97, blue: 0.98),
                    glass: Color(red: 0.62, green: 0.66, blue: 0.70),
                    isEgo: false)
        case 1, 3: // 自行车 / 摩托：窄车身 + 骑行者
            let w = max(0.8 * pxPerMeter, 16)
            if let tc = threatColor {
                drawThreatGlow(ctx: ctx, center: center, width: w, length: w * 2.4, color: tc)
            }
            drawCar(ctx: ctx, center: center, width: w, length: w * 2.4,
                    body: Color(red: 0.92, green: 0.93, blue: 0.95),
                    glass: Color(red: 0.35, green: 0.38, blue: 0.42),
                    isEgo: false)
            drawPerson(ctx: ctx, center: center, height: max(1.1 * pxPerMeter, 22))
        case 0: // 行人：小人形标记
            if let tc = threatColor {
                ctx.fill(Path(ellipseIn: CGRect(x: center.x - 16, y: center.y - 16,
                                                width: 32, height: 32)),
                         with: .color(tc.opacity(0.30)))
            }
            drawPerson(ctx: ctx, center: center, height: max(1.4 * pxPerMeter, 26))
        case 9: // 交通灯：灯杆 + 红黄绿点
            drawTrafficLight(ctx: ctx, center: center)
        default:
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - 7, y: center.y - 7,
                                            width: 14, height: 14)),
                     with: .color(.white.opacity(0.9)))
        }

        // 距离标注（保留 LiDAR/估算来源）
        let text = det.distanceSource == .lidar
            ? "\(det.label) \(String(format: "%.1f", det.distance))m·LiDAR"
            : "\(det.label) \(Int(det.distance))m·估算"
        let labelY = center.y - max(1.9 * pxPerMeter, 36) * 1.35
        let resolved = ctx.resolve(Text(text).font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white))
        let textSize = resolved.measure(in: CGSize(width: 200, height: 30))
        let pill = CGRect(x: center.x - textSize.width / 2 - 6, y: labelY - textSize.height / 2 - 3,
                          width: textSize.width + 12, height: textSize.height + 6)
        ctx.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2),
                 with: .color(.black.opacity(0.45)))
        ctx.draw(resolved, at: CGPoint(x: center.x, y: labelY))
    }

    private func drawThreatGlow(ctx: GraphicsContext, center: CGPoint,
                                width: CGFloat, length: CGFloat, color: Color) {
        let rect = CGRect(x: center.x - width / 2 - 5, y: center.y - length / 2 - 5,
                          width: width + 10, height: length + 10)
        ctx.fill(Path(roundedRect: rect, cornerRadius: width * 0.35),
                 with: .color(color.opacity(0.32)))
        ctx.stroke(Path(roundedRect: rect, cornerRadius: width * 0.35),
                   with: .color(color.opacity(0.9)), lineWidth: 2)
    }

    // MARK: - 俯视轿车造型

    /// 俯视轿车：圆角流线车身、玻璃车顶、车轮、车灯、柔和阴影。车头朝上。
    private func drawCar(ctx: GraphicsContext, center: CGPoint, width w: CGFloat,
                         length l: CGFloat, body: Color, glass: Color, isEgo: Bool) {
        let x = center.x - w / 2
        let y = center.y - l / 2
        // 柔和阴影
        ctx.fill(Path(roundedRect: CGRect(x: x + 3, y: y + 5, width: w, height: l),
                      cornerRadius: w * 0.30),
                 with: .color(.black.opacity(0.35)))
        // 车轮（四角深色小块，略探出车身）
        let wheelW = w * 0.10, wheelL = l * 0.13
        for (wx, wy) in [(x - wheelW * 0.4, y + l * 0.13), (x + w - wheelW * 0.6, y + l * 0.13),
                         (x - wheelW * 0.4, y + l * 0.74), (x + w - wheelW * 0.6, y + l * 0.74)] {
            ctx.fill(Path(roundedRect: CGRect(x: wx, y: wy, width: wheelW, height: wheelL),
                          cornerRadius: wheelW * 0.4),
                     with: .color(Color(red: 0.05, green: 0.05, blue: 0.06)))
        }
        // 车身：贝塞尔流线轮廓（车头收窄圆润、车尾略宽）
        var bodyPath = Path()
        bodyPath.move(to: CGPoint(x: center.x, y: y)) // 车头中心
        bodyPath.addCurve(to: CGPoint(x: x + w, y: y + l * 0.22),
                          control1: CGPoint(x: x + w * 0.82, y: y),
                          control2: CGPoint(x: x + w, y: y + l * 0.08))
        bodyPath.addCurve(to: CGPoint(x: x + w, y: y + l * 0.88),
                          control1: CGPoint(x: x + w, y: y + l * 0.55),
                          control2: CGPoint(x: x + w, y: y + l * 0.75))
        bodyPath.addCurve(to: CGPoint(x: center.x, y: y + l),
                          control1: CGPoint(x: x + w * 0.85, y: y + l),
                          control2: CGPoint(x: x + w * 0.65, y: y + l))
        bodyPath.addCurve(to: CGPoint(x: x, y: y + l * 0.88),
                          control1: CGPoint(x: x + w * 0.35, y: y + l),
                          control2: CGPoint(x: x + w * 0.15, y: y + l))
        bodyPath.addCurve(to: CGPoint(x: x, y: y + l * 0.22),
                          control1: CGPoint(x: x, y: y + l * 0.75),
                          control2: CGPoint(x: x, y: y + l * 0.55))
        bodyPath.addCurve(to: CGPoint(x: center.x, y: y),
                          control1: CGPoint(x: x, y: y + l * 0.08),
                          control2: CGPoint(x: x + w * 0.18, y: y))
        bodyPath.closeSubpath()
        // 车身渐变（左亮右暗出立体感）
        ctx.fill(bodyPath, with: .linearGradient(
            Gradient(colors: [body.opacity(1.0), body.opacity(0.82)]),
            startPoint: CGPoint(x: x, y: y), endPoint: CGPoint(x: x + w, y: y + l)))
        ctx.stroke(bodyPath, with: .color(.black.opacity(isEgo ? 0.55 : 0.18)), lineWidth: 1)
        // 玻璃车顶（前挡+车顶+后挡一体深色区）
        let glassRect = CGRect(x: x + w * 0.14, y: y + l * 0.24,
                               width: w * 0.72, height: l * 0.52)
        ctx.fill(Path(roundedRect: glassRect, cornerRadius: w * 0.20),
                 with: .linearGradient(
                    Gradient(colors: [glass, glass.opacity(0.75)]),
                    startPoint: CGPoint(x: glassRect.minX, y: glassRect.minY),
                    endPoint: CGPoint(x: glassRect.maxX, y: glassRect.maxY)))
        // 车顶高光
        ctx.fill(Path(roundedRect: CGRect(x: x + w * 0.20, y: y + l * 0.30,
                                          width: w * 0.16, height: l * 0.38),
                      cornerRadius: w * 0.08),
                 with: .color(.white.opacity(isEgo ? 0.14 : 0.28)))
        // 前大灯
        let lampW = w * 0.20, lampH = max(l * 0.025, 2.5)
        for lx in [x + w * 0.10, x + w * 0.70] {
            ctx.fill(Path(roundedRect: CGRect(x: lx, y: y + l * 0.035,
                                              width: lampW, height: lampH),
                          cornerRadius: lampH / 2),
                     with: .color(Color(red: 0.85, green: 0.92, blue: 1.0).opacity(0.95)))
        }
        // 尾灯（红色贯穿式）
        ctx.fill(Path(roundedRect: CGRect(x: x + w * 0.12, y: y + l * 0.945,
                                          width: w * 0.76, height: lampH),
                      cornerRadius: lampH / 2),
                 with: .color(Color(red: 0.90, green: 0.15, blue: 0.15).opacity(0.9)))
        // 后视镜
        for mx in [x - w * 0.06, x + w * 0.98] {
            ctx.fill(Path(roundedRect: CGRect(x: mx, y: y + l * 0.27,
                                              width: w * 0.08, height: l * 0.045),
                          cornerRadius: 2),
                     with: .color(body))
        }
    }

    /// 小人形标记（俯视/简化人形：头+躯干+双腿）
    private func drawPerson(ctx: GraphicsContext, center: CGPoint, height h: CGFloat) {
        // 阴影
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - h * 0.22, y: center.y + h * 0.34,
                                        width: h * 0.44, height: h * 0.14)),
                 with: .color(.black.opacity(0.35)))
        let ink = Color.white
        let headR = h * 0.13
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - headR, y: center.y - h / 2,
                                        width: headR * 2, height: headR * 2)),
                 with: .color(ink))
        var body = Path()
        // 躯干
        body.move(to: CGPoint(x: center.x, y: center.y - h * 0.22))
        body.addLine(to: CGPoint(x: center.x, y: center.y + h * 0.12))
        // 双臂
        body.move(to: CGPoint(x: center.x - h * 0.24, y: center.y + h * 0.02))
        body.addLine(to: CGPoint(x: center.x, y: center.y - h * 0.16))
        body.addLine(to: CGPoint(x: center.x + h * 0.24, y: center.y + h * 0.02))
        // 双腿
        body.move(to: CGPoint(x: center.x, y: center.y + h * 0.12))
        body.addLine(to: CGPoint(x: center.x - h * 0.18, y: center.y + h * 0.48))
        body.move(to: CGPoint(x: center.x, y: center.y + h * 0.12))
        body.addLine(to: CGPoint(x: center.x + h * 0.18, y: center.y + h * 0.48))
        ctx.stroke(body, with: .color(ink),
                   style: StrokeStyle(lineWidth: max(h * 0.09, 2.5), lineCap: .round, lineJoin: .round))
    }

    private func drawTrafficLight(ctx: GraphicsContext, center: CGPoint) {
        let boxW: CGFloat = 14, boxH: CGFloat = 34
        let rect = CGRect(x: center.x - boxW / 2, y: center.y - boxH / 2,
                          width: boxW, height: boxH)
        ctx.fill(Path(roundedRect: rect, cornerRadius: 4),
                 with: .color(Color(red: 0.10, green: 0.10, blue: 0.12)))
        let colors: [Color] = [.red, Color(red: 1, green: 0.8, blue: 0.1), .green]
        for (i, c) in colors.enumerated() {
            let cy = rect.minY + boxH * (0.22 + 0.28 * CGFloat(i))
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - 3.5, y: cy - 3.5,
                                            width: 7, height: 7)),
                     with: .color(c))
        }
    }
}
