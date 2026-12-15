import SwiftUI
import AVFoundation

/// 摄像头实景预览 + 检测框叠加
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        if let connection = view.previewLayer.connection {
            connection.videoOrientation = .landscapeRight
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// 检测框叠加层（按画面填充裁剪方式映射归一化坐标）
struct DetectionOverlay: View {
    let detections: [Detection]
    /// 摄像头画面宽高比（16:9）
    var aspect: CGFloat = 16.0 / 9.0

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
                    Text("\(det.label) \(Int(det.confidence * 100))% · \(Int(det.distance))m")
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

    private func color(for det: Detection) -> Color {
        switch det.threat {
        case .danger: return .red
        case .warn: return .yellow
        case .normal: return .green
        }
    }
}
