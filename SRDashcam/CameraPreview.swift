import SwiftUI
import AVFoundation

/// 摄像头实景预览。
/// 单摄模式直接绑定 session；多摄模式用指定 input port 建连接，
/// 两路预览各绑一颗摄像头（广角/超广角）。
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
                connection.videoOrientation = .portrait  // 2.2 竖屏：预览与竖屏界面同向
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

/// 检测框叠加层（按画面填充裁剪方式映射归一化坐标）
struct DetectionOverlay: View {
    let detections: [Detection]
    /// 摄像头画面宽高比（竖屏 9:16，与采集帧 720x1280 一致）
    var aspect: CGFloat = 9.0 / 16.0

    var body: some View {
        GeometryReader { geo in
            let viewSize = geo.size
            // resizeAspectFill: 画面等比放大铺满，超出部分裁剪
            let scale = max(viewSize.width / aspect, viewSize.height)
            let drawnW = aspect * scale
            let drawnH = scale
            let offsetX = (viewSize.width - drawnW) / 2
            let offsetY = (viewSize.height - drawnH) / 2
            ZStack(alignment: .topLeading) {
                ForEach(detections) { det in
                    let rect = CGRect(
                        x: offsetX + det.box.minX * drawnW,
                        y: offsetY + det.box.minY * drawnH,
                        width: det.box.width * drawnW,
                        height: det.box.height * drawnH)
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(color(for: det), lineWidth: 2)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                    Text("\(det.label) \(Int(det.confidence * 100))% · \(distanceText(det))")
                        .font(.caption2.bold())
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(color(for: det))
                        .foregroundColor(.black)
                        .cornerRadius(3)
                        .offset(x: rect.minX, y: max(rect.minY - 18, 0))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func distanceText(_ det: Detection) -> String {
        switch det.distanceSource {
        case .lidar:
            return String(format: "%.1fm LiDAR实测", det.distance)
        case .estimated:
            return "\(Int(det.distance))m 估算"
        }
    }

    private func color(for det: Detection) -> Color {
        switch det.threat {
        case .danger: return .red
        case .warn: return .yellow
        case .normal: return .green
        }
    }
}
