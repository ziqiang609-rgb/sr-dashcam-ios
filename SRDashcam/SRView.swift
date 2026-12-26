import SwiftUI
import Foundation

/// SR 感知视图（2.3，天神之眼风味竖屏）：深色背景 + 银蓝本车在下方中央，
/// 真实检出的车道线向远处收拢、蓝色引导带位于车道中央，周边车辆按真实
/// 检测位置（LiDAR 实测 / 单目估算距离）透视落点。
///
/// 只做感知显示，不控制车辆。车道线检不出就不画线（只留 faint 中央引导带），
/// 没有目标时只有自车，不填充任何模拟车辆或假车道线。
struct SRView: View {
    let detections: [Detection]
    /// 车道线检测结果（经典 CV）；两侧为 nil = 未检出，不画假线
    var lanes: LaneLines = .none
    /// GPS 车速（km/h），nil = 无定位（轨迹带箭头/车道虚线不滚动）
    var speedKmh: Double? = nil
    /// 前车过近预警等级（红级时边缘红闪）
    var alertLevel: CollisionAlertLevel = .none
    /// 透视显示的参考距离（米）；更远的目标贴近地平线显示
    var range: Double = 50

    /// 已行驶滚动距离（米），按真实车速积分；静止/无定位时不增长
    @State private var scrollMeters: Double = 0
    /// 动感时钟（秒），驱动自车浮动与红闪
    @State private var clock: Double = 0
    @State private var lastTick: Date?
    private let ticker = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            // 地平线（消失点高度）与自车位置：竖屏下自车靠下、轨迹带向上收窄
            let horizonY = size.height * 0.26
            let egoY = size.height * 0.76
            // 自车动感（2.1）：行驶中轻微上下浮动 + 横向微摆，幅度随车速增长，静止归零
            let speedFactor = min(max((speedKmh ?? 0) / 40.0, 0), 1)
            let bob = CGFloat(sin(clock * 7.0)) * 1.6 * CGFloat(speedFactor)
            let sway = CGFloat(sin(clock * 2.3)) * 0.9 * CGFloat(speedFactor)
            let ego = CGPoint(x: size.width / 2 + sway, y: egoY + bob)
            Canvas { ctx, canvasSize in
                drawBackground(ctx: ctx, size: canvasSize)
                drawRoadAndPath(ctx: ctx, size: canvasSize, horizonY: horizonY, egoY: egoY)
                // 真实检测目标（远的先画，近的压在上面）
                for det in detections.sorted(by: { $0.distance > $1.distance }) {
                    drawDetection(ctx: ctx, det: det, size: canvasSize,
                                  horizonY: horizonY, egoY: egoY)
                }
                // 自车：银蓝俯视轿车，下方中央（红级预警时带红光晕）
                let egoW = min(canvasSize.width * 0.23, 92)
                if alertLevel == .danger {
                    let pulse = 0.35 + 0.30 * sin(clock * 10.0)
                    drawThreatGlow(ctx: ctx, center: ego, width: egoW, length: egoW * 2.45,
                                   color: Color.red.opacity(pulse))
                }
                drawCar(ctx: ctx, center: ego, width: egoW, length: egoW * 2.45,
                        body: Color(red: 0.62, green: 0.74, blue: 0.92),
                        glass: Color(red: 0.08, green: 0.14, blue: 0.26),
                        isEgo: true)
                // 过近预警：边缘红闪 / 黄框（提示音关掉时仍有视觉提醒）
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
                               with: .color(Color(red: 1, green: 0.8, blue: 0.1).opacity(0.65)),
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
            // 滚动速度 = 真实车速；无定位/静止不滚（不猜车速造动感）
            if let speedKmh, speedKmh > 0.5 {
                scrollMeters += speedKmh / 3.6 * dt
            }
        }
    }

    // MARK: - 透视投影

    /// 把「横向米数 / 纵向距离米数」投影到屏幕。
    /// 纵向用双曲透视：距离 0 落在自车行，距离越远越贴近地平线；
    /// 横向按该深度处轨迹带半宽换算（本车道半宽约 1.8m 与带边对齐），
    /// 相邻车道目标自然落在带外。scale 为该深度处目标的绘制缩放。
    private func project(lateral: Double, distance: Double, size: CGSize,
                         horizonY: CGFloat, egoY: CGFloat) -> (point: CGPoint, scale: CGFloat) {
        let d = max(distance, -4)
        let f = 7.0 / (7.0 + d)  // d=0 → 1，d=7 → 0.5，d=33 → 约 0.18
        let y = horizonY + (egoY - horizonY) * CGFloat(f)
        let half = pathHalfWidth(atY: y, size: size, horizonY: horizonY)
        let x = size.width / 2 + CGFloat(lateral) * half / 1.8
        let scale = CGFloat(pow(min(max(f, 0.02), 1.6), 0.65))
        return (CGPoint(x: x, y: y), scale)
    }

    /// 轨迹带在某屏幕高度处的半宽：带边是直边，向消失点线性收窄。
    private func pathHalfWidth(atY y: CGFloat, size: CGSize, horizonY: CGFloat) -> CGFloat {
        let maxHalf = size.width * 0.30  // 屏幕底部处半宽（与车道线近端量级对齐）
        let t = (y - horizonY) / max(size.height - horizonY, 1)
        return max(maxHalf * t, 1)
    }

    // MARK: - 背景 / 路面 / 轨迹带

    private func drawBackground(ctx: GraphicsContext, size: CGSize) {
        // 深色天神之眼风味：深蓝黑竖向渐变，远处略亮（地平线辉光感）
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
            Gradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.16),
                              Color(red: 0.04, green: 0.06, blue: 0.13),
                              Color(red: 0.02, green: 0.03, blue: 0.08),
                              Color(red: 0.01, green: 0.02, blue: 0.05)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
    }

    /// 把归一化图像 x 映射到屏幕 x：near 为 true 用近端（屏幕底部）比例，
    /// 远端向画面中心压缩，车道线因此向远处收拢。
    /// 这是显示映射而非标定换算，本车相对车道线的左右偏移方向是真实的，
    /// 精确横向米数仍以检测目标的 srPoint 为准。
    private func laneScreenX(normalizedX: Double, near: Bool, size: CGSize) -> CGFloat {
        let spread: CGFloat = near ? 1.30 : 0.62
        return size.width / 2 + CGFloat(normalizedX - 0.5) * size.width * spread
    }

    private func drawRoadAndPath(ctx: GraphicsContext, size: CGSize,
                                 horizonY: CGFloat, egoY: CGFloat) {
        let cx = size.width / 2
        // 路面梯形（深灰蓝，微亮于背景，让引导带与车道线有依托）
        let roadTopHalf = size.width * 0.05
        let roadBottomHalf = size.width * 0.52
        var road = Path()
        road.move(to: CGPoint(x: cx - roadTopHalf, y: horizonY))
        road.addLine(to: CGPoint(x: cx + roadTopHalf, y: horizonY))
        road.addLine(to: CGPoint(x: cx + roadBottomHalf, y: size.height))
        road.addLine(to: CGPoint(x: cx - roadBottomHalf, y: size.height))
        road.closeSubpath()
        ctx.fill(road, with: .linearGradient(
            Gradient(colors: [Color(red: 0.10, green: 0.14, blue: 0.24).opacity(0.55),
                              Color(red: 0.07, green: 0.10, blue: 0.18).opacity(0.85)]),
            startPoint: CGPoint(x: 0, y: horizonY),
            endPoint: CGPoint(x: 0, y: size.height)))

        // 车道线屏幕端点（近端在屏幕底部、远端贴近地平线）
        let nearY = size.height
        let farY = horizonY + 6
        func endpoints(_ line: LaneLine) -> (near: CGPoint, far: CGPoint) {
            (near: CGPoint(x: laneScreenX(normalizedX: line.nearX, near: true, size: size),
                           y: nearY),
             far: CGPoint(x: laneScreenX(normalizedX: line.farX, near: false, size: size),
                          y: farY))
        }

        if let left = lanes.left, let right = lanes.right {
            // 双线已识别：蓝色引导带填满两条真实车道线之间
            let l = endpoints(left)
            let r = endpoints(right)
            var band = Path()
            band.move(to: l.far)
            band.addLine(to: r.far)
            band.addLine(to: r.near)
            band.addLine(to: l.near)
            band.closeSubpath()
            ctx.fill(band, with: .linearGradient(
                Gradient(colors: [Color(red: 0.10, green: 0.50, blue: 1.0).opacity(0.30),
                                  Color(red: 0.02, green: 0.40, blue: 0.98).opacity(0.48)]),
                startPoint: CGPoint(x: 0, y: horizonY),
                endPoint: CGPoint(x: 0, y: size.height)))
            drawLaneLine(ctx: ctx, near: l.near, far: l.far)
            drawLaneLine(ctx: ctx, near: r.near, far: r.far)
        } else if let single = lanes.left ?? lanes.right {
            // 单侧识别：只画检出的那条线 + faint 中央引导带，不补假线
            drawGuideBand(ctx: ctx, size: size, horizonY: horizonY, alpha: 0.20)
            let e = endpoints(single)
            drawLaneLine(ctx: ctx, near: e.near, far: e.far)
        } else {
            // 未检出：只有 faint 中央引导带，无任何车道线（状态文案如实显示未检出）
            drawGuideBand(ctx: ctx, size: size, horizonY: horizonY, alpha: 0.16)
        }

        // 带上白色前进箭头：每 7 米一个，位置随真实车速向自车滚动；
        // 静止/无定位时停住，不制造假行驶感
        let arrowCycle = 7.0
        let arrowOffset = scrollMeters.truncatingRemainder(dividingBy: arrowCycle)
        for i in 0..<9 {
            let d = 5.0 + Double(i) * arrowCycle - arrowOffset
            guard d > 1.5, d < range + 10 else { continue }
            let (p, scale) = project(lateral: 0, distance: d, size: size,
                                     horizonY: horizonY, egoY: egoY)
            drawArrow(ctx: ctx, center: p, size: max(30 * scale, 7))
        }
    }

    /// 中央蓝色引导带（车道线未检出/单侧时用，透明度低以示非实测车道）
    private func drawGuideBand(ctx: GraphicsContext, size: CGSize,
                               horizonY: CGFloat, alpha: Double) {
        let cx = size.width / 2
        let topHalf = pathHalfWidth(atY: horizonY + 2, size: size, horizonY: horizonY)
        let bottomHalf = pathHalfWidth(atY: size.height, size: size, horizonY: horizonY)
        var band = Path()
        band.move(to: CGPoint(x: cx - topHalf, y: horizonY + 2))
        band.addLine(to: CGPoint(x: cx + topHalf, y: horizonY + 2))
        band.addLine(to: CGPoint(x: cx + bottomHalf, y: size.height))
        band.addLine(to: CGPoint(x: cx - bottomHalf, y: size.height))
        band.closeSubpath()
        ctx.fill(band, with: .linearGradient(
            Gradient(colors: [Color(red: 0.10, green: 0.50, blue: 1.0).opacity(alpha * 0.7),
                              Color(red: 0.02, green: 0.40, blue: 0.98).opacity(alpha)]),
            startPoint: CGPoint(x: 0, y: horizonY),
            endPoint: CGPoint(x: 0, y: size.height)))
    }

    /// 一条真实检出的车道线：青白辉光实线（拟合直线，非标线虚实样式的断言）
    private func drawLaneLine(ctx: GraphicsContext, near: CGPoint, far: CGPoint) {
        var line = Path()
        line.move(to: near)
        line.addLine(to: far)
        ctx.stroke(line, with: .color(Color(red: 0.25, green: 0.75, blue: 1.0).opacity(0.35)),
                   style: StrokeStyle(lineWidth: 9, lineCap: .round))
        ctx.stroke(line, with: .color(Color(red: 0.85, green: 0.95, blue: 1.0).opacity(0.95)),
                   style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
    }

    /// 轨迹带上的白色上箭头（参考图带内箭头）
    private func drawArrow(ctx: GraphicsContext, center: CGPoint, size s: CGFloat) {
        var arrow = Path()
        arrow.move(to: CGPoint(x: center.x, y: center.y - s * 0.55))
        arrow.addLine(to: CGPoint(x: center.x + s * 0.34, y: center.y - s * 0.05))
        arrow.addLine(to: CGPoint(x: center.x + s * 0.13, y: center.y - s * 0.05))
        arrow.addLine(to: CGPoint(x: center.x + s * 0.13, y: center.y + s * 0.55))
        arrow.addLine(to: CGPoint(x: center.x - s * 0.13, y: center.y + s * 0.55))
        arrow.addLine(to: CGPoint(x: center.x - s * 0.13, y: center.y - s * 0.05))
        arrow.addLine(to: CGPoint(x: center.x - s * 0.34, y: center.y - s * 0.05))
        arrow.closeSubpath()
        ctx.fill(arrow, with: .color(.white.opacity(0.85)))
    }

    // MARK: - 检测目标

    private func drawDetection(ctx: GraphicsContext, det: Detection, size: CGSize,
                               horizonY: CGFloat, egoY: CGFloat) {
        let p = det.srPoint
        guard p.y > -4, p.y < range + 15 else { return }
        let (center, scale) = project(lateral: p.x, distance: p.y, size: size,
                                      horizonY: horizonY, egoY: egoY)
        let egoW = min(size.width * 0.23, 92)
        let threatColor: Color? = det.threat == .danger ? .red
            : det.threat == .warn ? Color(red: 1, green: 0.8, blue: 0.1) : nil

        switch det.classId {
        case 2, 5, 7: // 汽车 / 公交 / 货车：白色俯视车（大车更长更宽）
            let baseW: CGFloat = det.classId == 2 ? egoW : egoW * 1.3
            let ratio: CGFloat = det.classId == 2 ? 2.45 : 3.4
            let w = max(baseW * scale, 15)
            if let tc = threatColor {
                drawThreatGlow(ctx: ctx, center: center, width: w, length: w * ratio, color: tc)
            }
            drawCar(ctx: ctx, center: center, width: w, length: w * ratio,
                    body: Color(red: 0.88, green: 0.91, blue: 0.96),
                    glass: Color(red: 0.16, green: 0.22, blue: 0.36),
                    isEgo: false)
        case 1, 3: // 自行车 / 摩托：窄车身 + 骑行者
            let w = max(egoW * 0.42 * scale, 10)
            if let tc = threatColor {
                drawThreatGlow(ctx: ctx, center: center, width: w, length: w * 2.4, color: tc)
            }
            drawCar(ctx: ctx, center: center, width: w, length: w * 2.4,
                    body: Color(red: 0.85, green: 0.88, blue: 0.94),
                    glass: Color(red: 0.16, green: 0.22, blue: 0.36),
                    isEgo: false)
            drawPerson(ctx: ctx, center: center, height: max(56 * scale, 15),
                       ink: Color(red: 0.92, green: 0.95, blue: 1.0))
        case 0: // 行人：小人形标记
            if let tc = threatColor {
                ctx.fill(Path(ellipseIn: CGRect(x: center.x - 16, y: center.y - 16,
                                                width: 32, height: 32)),
                         with: .color(tc.opacity(0.30)))
            }
            drawPerson(ctx: ctx, center: center, height: max(64 * scale, 18),
                       ink: Color(red: 0.92, green: 0.95, blue: 1.0))
        case 9: // 交通灯：灯杆 + 红黄绿点
            drawTrafficLight(ctx: ctx, center: center, scale: scale)
        default:
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - 7, y: center.y - 7,
                                            width: 14, height: 14)),
                     with: .color(.white.opacity(0.9)))
        }

        // 距离标注（逐目标保留实测 / 估算来源）
        let text = det.distanceSource == .lidar
            ? "\(det.label) \(String(format: "%.1f", det.distance))m·LiDAR实测"
            : "\(det.label) \(Int(det.distance))m·估算"
        let labelY = center.y - max(egoW * scale, 15) * 1.45
        let resolved = ctx.resolve(Text(text).font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white))
        let textSize = resolved.measure(in: CGSize(width: 220, height: 30))
        let pill = CGRect(x: center.x - textSize.width / 2 - 6, y: labelY - textSize.height / 2 - 3,
                          width: textSize.width + 12, height: textSize.height + 6)
        ctx.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2),
                 with: .color(.black.opacity(0.50)))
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
                 with: .color(.black.opacity(0.28)))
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
                          control1: CGPoint(x: x, y: y + l * 0.75),
                          control2: CGPoint(x: x, y: y + l * 0.55))
        bodyPath.addCurve(to: CGPoint(x: x, y: y + l * 0.22),
                          control1: CGPoint(x: x, y: y + l * 0.75),
                          control2: CGPoint(x: x + w * 0.18, y: y))
        bodyPath.closeSubpath()
        // 车身渐变（左亮右暗出立体感）
        ctx.fill(bodyPath, with: .linearGradient(
            Gradient(colors: [body.opacity(1.0), body.opacity(0.82)]),
            startPoint: CGPoint(x: x, y: y), endPoint: CGPoint(x: x + w, y: y + l)))
        ctx.stroke(bodyPath, with: .color(.black.opacity(isEgo ? 0.55 : 0.25)), lineWidth: 1)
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

    /// 小人形标记（简化人形：头+躯干+双腿）
    private func drawPerson(ctx: GraphicsContext, center: CGPoint, height h: CGFloat, ink: Color) {
        // 阴影
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - h * 0.22, y: center.y + h * 0.34,
                                        width: h * 0.44, height: h * 0.14)),
                 with: .color(.black.opacity(0.25)))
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

    private func drawTrafficLight(ctx: GraphicsContext, center: CGPoint, scale: CGFloat) {
        let boxW = max(14 * scale, 9), boxH = boxW * 2.4
        let rect = CGRect(x: center.x - boxW / 2, y: center.y - boxH / 2,
                          width: boxW, height: boxH)
        ctx.fill(Path(roundedRect: rect, cornerRadius: 4),
                 with: .color(Color(red: 0.10, green: 0.10, blue: 0.12)))
        let colors: [Color] = [.red, Color(red: 1, green: 0.8, blue: 0.1), .green]
        for (i, c) in colors.enumerated() {
            let cy = rect.minY + boxH * (0.22 + 0.28 * CGFloat(i))
            let r = boxW * 0.25
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: cy - r,
                                            width: r * 2, height: r * 2)),
                     with: .color(c))
        }
    }
}
