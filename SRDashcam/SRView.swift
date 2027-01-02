import SwiftUI
import Foundation

/// AR 车道叠加层（2.5，横屏实景之上；原 2.3 竖屏 SR 轨迹带界面已退役，
/// 文件名保留以免工程/同步清单变动）。
///
/// - 本车道梯形安全区：仅当真实检出双侧车道线时，沿两条拟合线在路面
///   铺红（近）/ 黄（中）/ 青绿（远）三段半透明色带；分段按图像 y
///   （近似距离带，未做相机标定，不是精确米数分界）。
/// - 只检出单侧时只画那条线，不补假线、不铺梯形；未检出什么都不画。
/// - 预警时画面边缘红色边框闪烁（alertActive 由 ContentView 判定）。
///
/// 坐标与检测框共用 ARMapping（16:9 帧 resizeAspectFill 裁剪映射），
/// 叠加层须与预览同为全屏尺寸，梯形才能贴合实景路面。
/// 只做感知显示，不控制车辆。
struct AROverlayView: View {
    /// 车道线检测结果（经典 CV）；两侧为 nil = 未检出，不画假线
    var lanes: LaneLines = .none
    /// 是否处于预警（前车过近/保持车距/侧方车辆/前方行人）
    var alertActive: Bool = false

    var body: some View {
        GeometryReader { geo in
            let mapping = ARMapping(viewSize: geo.size)
            ZStack {
                Canvas { ctx, _ in
                    drawLanes(ctx: ctx, mapping: mapping)
                }
                if alertActive {
                    // 红色边框闪烁：约 0.3 秒一相位，在亮/暗之间切换
                    TimelineView(.periodic(from: .now, by: 0.3)) { timeline in
                        let phase = Int(timeline.date.timeIntervalSince1970 / 0.3) % 2
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.red.opacity(phase == 0 ? 0.95 : 0.25),
                                    lineWidth: 5)
                            .padding(3)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 车道梯形 / 车道线

    /// 车道线在归一化图像 y 处的 x（nearX 在 y=1、farX 在 y=0.45，线性插值）
    private func laneX(_ line: LaneLine, atY y: Double) -> Double {
        let t = (1.0 - y) / (1.0 - 0.45)
        return line.nearX + (line.farX - line.nearX) * t
    }

    private func drawLanes(ctx: GraphicsContext, mapping: ARMapping) {
        if let left = lanes.left, let right = lanes.right {
            // 双侧真实检出：梯形安全区按近/中/远分段铺色
            // （y 越大离本车越近；0.45 为车道线远端定义处）
            let bands: [(topY: Double, bottomY: Double, color: Color)] = [
                (0.45, 0.62, Color(red: 0.10, green: 0.85, blue: 0.65)),  // 远：青绿
                (0.62, 0.82, Color(red: 1.0, green: 0.80, blue: 0.15)),   // 中：黄
                (0.82, 1.00, Color(red: 1.0, green: 0.25, blue: 0.20))    // 近：红
            ]
            for band in bands {
                var path = Path()
                path.move(to: mapping.point(x: laneX(left, atY: band.bottomY),
                                            y: band.bottomY))
                path.addLine(to: mapping.point(x: laneX(right, atY: band.bottomY),
                                               y: band.bottomY))
                path.addLine(to: mapping.point(x: laneX(right, atY: band.topY),
                                               y: band.topY))
                path.addLine(to: mapping.point(x: laneX(left, atY: band.topY),
                                               y: band.topY))
                path.closeSubpath()
                ctx.fill(path, with: .color(band.color.opacity(0.30)))
            }
            drawLaneLine(ctx: ctx, mapping: mapping, line: left)
            drawLaneLine(ctx: ctx, mapping: mapping, line: right)
        } else if let single = lanes.left ?? lanes.right {
            // 单侧识别：只画检出的那条线，不铺梯形、不补另一侧
            drawLaneLine(ctx: ctx, mapping: mapping, line: single)
        }
        // 未检出：不画任何车道元素（顶部信息栏如实显示「车道线未检出」）
    }

    /// 一条真实检出的车道线：青白实线（拟合直线，非标线虚实样式的断言）
    private func drawLaneLine(ctx: GraphicsContext, mapping: ARMapping, line: LaneLine) {
        var path = Path()
        path.move(to: mapping.point(x: line.nearX, y: 1.0))
        path.addLine(to: mapping.point(x: line.farX, y: 0.45))
        ctx.stroke(path, with: .color(Color(red: 0.20, green: 0.80, blue: 1.0).opacity(0.45)),
                   style: StrokeStyle(lineWidth: 7, lineCap: .round))
        ctx.stroke(path, with: .color(Color(red: 0.88, green: 0.96, blue: 1.0).opacity(0.95)),
                   style: StrokeStyle(lineWidth: 3, lineCap: .round))
    }
}
