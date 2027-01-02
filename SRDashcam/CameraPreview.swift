import SwiftUI
import AVFoundation

/// 摄像头实景预览（2.5 横屏全屏底图）。
/// 单摄模式直接绑定 session；多摄模式用指定 input port 建连接，
/// 两路预览各绑一颗摄像头（广角/超广角），主摄铺满全屏、
/// 第二路小窗贴边（见 ContentView）。
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    /// 多摄模式下预先建好连接的预览层；nil 表示单摄自动连接
    var previewLayer: AVCaptureVideoPreviewLayer?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        if let previewLayer {
            view.replacePreviewLayer(with: previewLayer)
        } else {
            view.previewLayer.videoGravity = .resizeAspectFill
            view.previewLayer.session = session
            if let connection = view.previewLayer.connection {
                // 2.5 横屏：预览与界面锁定方向（landscapeRight）同向
                connection.videoOrientation = .landscapeRight
            }
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        private var _previewLayer: AVCaptureVideoPreviewLayer?

        var previewLayer: AVCaptureVideoPreviewLayer {
            if let _previewLayer { return _previewLayer }
            let layer = AVCaptureVideoPreviewLayer()
            replacePreviewLayer(with: layer)
            return layer
        }

        func replacePreviewLayer(with newLayer: AVCaptureVideoPreviewLayer) {
            _previewLayer?.removeFromSuperlayer()
            _previewLayer = newLayer
            newLayer.frame = bounds
            layer.addSublayer(newLayer)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            _previewLayer?.frame = bounds
        }
    }
}

/// 归一化图像坐标 → 全屏屏幕坐标的映射（2.5）。
/// 预览层为 resizeAspectFill：16:9 帧（1280x720）等比放大铺满屏幕，
/// 超出部分裁剪（19.5:9 屏幕上下各裁约 9%）。
/// 检测框、AR 标签、车道梯形必须共用同一映射，才能与实景对齐；
/// 调用方须让预览与叠加层同为全屏（含安全区外）尺寸。
struct ARMapping {
    let viewSize: CGSize
    /// 摄像头画面宽高比（横屏 16:9，与采集帧 1280x720 一致）
    var aspect: CGFloat = 16.0 / 9.0

    private var scale: CGFloat { max(viewSize.width / aspect, viewSize.height) }
    private var drawnW: CGFloat { aspect * scale }
    private var drawnH: CGFloat { scale }
    private var offsetX: CGFloat { (viewSize.width - drawnW) / 2 }
    private var offsetY: CGFloat { (viewSize.height - drawnH) / 2 }

    /// 归一化点（左上原点 0...1）→ 屏幕点
    func point(x: Double, y: Double) -> CGPoint {
        CGPoint(x: offsetX + CGFloat(x) * drawnW,
                y: offsetY + CGFloat(y) * drawnH)
    }

    /// 归一化检测框 → 屏幕矩形
    func rect(for box: CGRect) -> CGRect {
        CGRect(x: offsetX + box.minX * drawnW,
               y: offsetY + box.minY * drawnH,
               width: box.width * drawnW,
               height: box.height * drawnH)
    }
}

/// AR 检测叠加层（2.5）：每个目标画细框，正上方黑色圆角小标签
/// 「轿车·19km/h·20m」= 类型 · 对方车速估算 · 距离。
/// 车速算不出显示 --（不编造）；距离单摄为估算（顶部图例注明），
/// LiDAR 近距实测时标签内标注「实测」并显示一位小数。
struct DetectionOverlay: View {
    let detections: [Detection]
    /// 逐目标对方车速估算（km/h），按 Detection.id 索引；缺失显示 --
    var speedEstimates: [UUID: Double] = [:]

    var body: some View {
        GeometryReader { geo in
            let mapping = ARMapping(viewSize: geo.size)
            ZStack(alignment: .topLeading) {
                ForEach(detections) { det in
                    let rect = mapping.rect(for: det.box)
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(color(for: det), lineWidth: 2)
                        .frame(width: max(rect.width, 4), height: max(rect.height, 4))
                        .position(x: rect.midX, y: rect.midY)
                    Text(labelText(det))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.black.opacity(0.72))
                        .cornerRadius(4)
                        .position(x: min(max(rect.midX, 56), max(geo.size.width - 56, 56)),
                                  y: labelY(rect: rect))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// 标签贴在框正上方；框顶太靠上时改放框内顶部，避免被信息栏遮住
    private func labelY(rect: CGRect) -> CGFloat {
        rect.minY > 76 ? rect.minY - 11 : rect.minY + 11
    }

    private func labelText(_ det: Detection) -> String {
        let speed = speedEstimates[det.id]
            .map { "\(Int($0.rounded()))km/h" } ?? "--km/h"
        let distance: String
        switch det.distanceSource {
        case .lidar:
            distance = String(format: "%.1fm实测", det.distance)
        case .estimated:
            distance = "\(Int(det.distance.rounded()))m"
        }
        return "\(det.arLabel)·\(speed)·\(distance)"
    }

    private func color(for det: Detection) -> Color {
        switch det.threat {
        case .danger: return .red
        case .warn: return Color(red: 1, green: 0.72, blue: 0.15)
        case .normal: return Color(red: 0.15, green: 0.85, blue: 0.95)
        }
    }
}
