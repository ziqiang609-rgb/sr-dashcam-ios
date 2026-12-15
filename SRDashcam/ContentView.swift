import SwiftUI

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var location = LocationManager()
    @State private var detections: [Detection] = []
    @State private var detectorMessage: String? = "识别模型加载中…"
    @State private var showClips = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    // 左侧 SR 俯视图（真实检测）
                    ZStack(alignment: .topLeading) {
                        SRView(detections: detections)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SR 实时感知").font(.headline)
                            Text(detectorMessage ?? "单摄像头感知 · 距离为估算，不能替代驾驶判断")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(10)
                    }
                    .frame(width: geo.size.width * 0.38)

                    // 右侧摄像头实景 + 检测框
                    ZStack {
                        Color.black
                        if camera.isRunning {
                            CameraPreview(session: camera.session)
                            DetectionOverlay(detections: detections)
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "video.slash").font(.largeTitle)
                                Text(camera.cameraError ?? "摄像头启动中…")
                                    .font(.subheadline).multilineTextAlignment(.center)
                            }
                            .foregroundColor(.secondary).padding()
                        }
                        // 车速
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                VStack(spacing: 0) {
                                    Text(location.speedKmh.map { String(format: "%.0f", $0) } ?? "--")
                                        .font(.system(size: 44, weight: .bold, design: .rounded))
                                    Text("km/h").font(.caption).foregroundColor(.secondary)
                                }
                                .padding(10)
                                .background(.black.opacity(0.45))
                                .cornerRadius(12)
                                .padding(12)
                            }
                        }
                    }
                }

                bottomBar
            }
        }
        .background(Color.black)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true  // 屏幕常亮
            camera.location = location
            camera.detector.onDetections = { detections = $0 }
            camera.detector.onStateChange = { state in
                switch state {
                case .loading: detectorMessage = "识别模型加载中…"
                case .ready: detectorMessage = nil
                case .failed(let msg): detectorMessage = msg
                }
            }
            camera.detector.load()
            camera.start()
            location.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                camera.handleBackground()
            }
        }
        .sheet(isPresented: $showClips) {
            ClipsView(camera: camera)
        }
        .alert("录制中断", isPresented: Binding(
            get: { camera.interruptedMessage != nil },
            set: { if !$0 { camera.interruptedMessage = nil } })) {
            Button("重新开始录制") {
                camera.interruptedMessage = nil
                camera.startRecording()
            }
            Button("知道了", role: .cancel) { camera.interruptedMessage = nil }
        } message: {
            Text(camera.interruptedMessage ?? "")
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 16) {
            // 录制按钮
            Button {
                camera.toggleRecording()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(camera.isRecording ? Color.red : Color.white)
                        .frame(width: 16, height: 16)
                    Text(camera.isRecording
                         ? "录制中 \(formatTime(camera.recordingSeconds))"
                         : "开始录制")
                        .font(.headline)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(camera.isRecording ? Color.red.opacity(0.25) : Color.white.opacity(0.15))
                .cornerRadius(24)
            }
            .foregroundColor(.white)

            // 紧急锁定
            Button {
                camera.lockCurrentSegment()
            } label: {
                Label("紧急锁定", systemImage: "lock.fill")
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(Color.yellow.opacity(0.25))
                    .cornerRadius(24)
            }
            .foregroundColor(.yellow)
            .disabled(!camera.isRecording)
            .opacity(camera.isRecording ? 1 : 0.4)

            // 分段时长
            Picker("分段", selection: $camera.segmentMinutes) {
                Text("1分钟").tag(1)
                Text("2分钟").tag(2)
                Text("3分钟").tag(3)
            }
            .pickerStyle(.segmented)
            .frame(width: 210)

            Spacer()

            Text("保留最近 \(camera.keepUnlocked) 段未锁定")
                .font(.caption).foregroundColor(.secondary)

            Button {
                showClips = true
            } label: {
                Label("片段 (\(camera.clips.count))", systemImage: "film.stack")
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(Color.white.opacity(0.15))
                    .cornerRadius(24)
            }
            .foregroundColor(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(red: 0.07, green: 0.08, blue: 0.11))
    }

    private func formatTime(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
