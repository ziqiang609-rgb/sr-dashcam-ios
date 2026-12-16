import SwiftUI
import AVFoundation

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var location = LocationManager()
    @StateObject private var collisionAlert = CollisionAlerter()
    @State private var detectorMessage: String? = "识别模型加载中…"
    /// 当前选择的识别模型（与 Detector 的 UserDefaults 记忆一致）
    @State private var selectedModel: DetectionModel = Detector.savedModel()
    /// 最近一帧推理耗时（毫秒）与检出数，供模型对比
    @State private var inferenceMs: Double = 0
    @State private var detectionCount: Int = 0
    @State private var showClips = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    // 左侧 SR 俯视图（真实检测）
                    ZStack(alignment: .topLeading) {
                        SRView(detections: camera.detections,
                               speedKmh: location.speedKmh,
                               alertLevel: collisionAlert.level)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SR 实时感知").font(.headline).foregroundColor(.white)
                            Text(statusLine)
                                .font(.caption2).foregroundColor(.white.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("\(selectedModel.displayName) · \(String(format: "%.0f", inferenceMs))ms · 检出 \(detectionCount)")
                                .font(.caption2.bold()).foregroundColor(.cyan.opacity(0.9))
                            if collisionAlert.level != .none,
                               let dist = collisionAlert.nearestDistance {
                                Text(collisionAlert.level == .danger
                                     ? "⚠️ 前车过近 \(String(format: "%.1f", dist))m\(collisionAlert.nearestIsLiDAR ? "·LiDAR" : "·估算")"
                                     : "前车偏近 \(String(format: "%.1f", dist))m\(collisionAlert.nearestIsLiDAR ? "·LiDAR" : "·估算")")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(collisionAlert.level == .danger
                                                ? Color.red.opacity(0.85)
                                                : Color.orange.opacity(0.85))
                                    .cornerRadius(8)
                            }
                        }
                        .padding(10)
                    }
                    .frame(width: geo.size.width * 0.44)

                    // 右侧摄像头实景 + 检测框（+ 多摄画中画 / LiDAR 预览）
                    ZStack {
                        Color.black
                        mainPreview
                        DetectionOverlay(detections: camera.detections)
                        speedBadge
                    }
                }

                bottomBar
            }
        }
        .background(Color.black)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true  // 屏幕常亮
            camera.location = location
            camera.detector.onStateChange = { state in
                switch state {
                case .loading(let model):
                    selectedModel = model
                    detectorMessage = "\(model.displayName) 加载中…"
                case .ready(let model):
                    selectedModel = model
                    detectorMessage = nil
                case .failed(_, let msg):
                    selectedModel = camera.detector.currentModel  // 加载失败回退原模型
                    detectorMessage = msg
                }
            }
            camera.detector.onStats = { _, ms, count in
                inferenceMs = ms
                detectionCount = count
            }
            camera.detector.load()
            camera.start()
            location.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        // 前车过近预警：每帧检测 + 车速变化都重新评估（立即响应）
        .onReceive(camera.$detections) { detections in
            collisionAlert.evaluate(detections: detections, speedKmh: location.speedKmh)
        }
        .onReceive(location.$speedKmh) { speed in
            collisionAlert.evaluate(detections: camera.detections, speedKmh: speed)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                camera.handleBackground()
            } else if phase == .active {
                camera.handleForeground()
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

    private var statusLine: String {
        if let detectorMessage { return detectorMessage }
        if let modeMessage = camera.modeMessage { return modeMessage }
        if camera.lidarEnabled {
            return "LiDAR 实测（6m 内）· 更远为估算，不能替代驾驶判断"
        }
        if camera.multiCamEnabled {
            return "多摄开启 · 主摄\(camera.activeLens.rawValue) · 距离为估算"
        }
        return "单摄像头感知 · 距离为估算，不能替代驾驶判断"
    }

    // MARK: - 预览区

    @ViewBuilder
    private var mainPreview: some View {
        if camera.lidarEnabled {
            if let image = camera.lidar.previewImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipped()
            } else {
                placeholder(camera.lidar.statusMessage ?? "LiDAR 启动中…")
            }
        } else if camera.isRunning {
            if camera.multiCamEnabled {
                multiCamPreview
            } else {
                CameraPreview(session: camera.session)
                    .id("single-\(camera.sessionGeneration)")
            }
        } else {
            placeholder(camera.cameraError ?? "摄像头启动中…")
        }
    }


    /// 多摄双路预览：主摄全屏、第二路画中画，点画中画交换。
    /// 两路预览视图身份稳定，只改 frame/层级，不重复建连接。
    private var multiCamPreview: some View {
        GeometryReader { geo in
            let pipSize = CGSize(width: 200, height: 112)
            let pipOrigin = CGPoint(x: 12, y: 12)
            ZStack(alignment: .topLeading) {
                CameraPreview(session: camera.session, previewLayer: camera.widePreviewLayer)
                    .id("wide-\(camera.sessionGeneration)")
                    .frame(width: camera.activeLens == .wide ? geo.size.width : pipSize.width,
                           height: camera.activeLens == .wide ? geo.size.height : pipSize.height)
                    .offset(x: camera.activeLens == .wide ? 0 : pipOrigin.x,
                            y: camera.activeLens == .wide ? 0 : pipOrigin.y)
                    .zIndex(camera.activeLens == .wide ? 0 : 1)
                CameraPreview(session: camera.session, previewLayer: camera.ultraWidePreviewLayer)
                    .id("ultra-\(camera.sessionGeneration)")
                    .frame(width: camera.activeLens == .ultraWide ? geo.size.width : pipSize.width,
                           height: camera.activeLens == .ultraWide ? geo.size.height : pipSize.height)
                    .offset(x: camera.activeLens == .ultraWide ? 0 : pipOrigin.x,
                            y: camera.activeLens == .ultraWide ? 0 : pipOrigin.y)
                    .zIndex(camera.activeLens == .ultraWide ? 0 : 1)
                // 画中画边框 + 标签 + 点按切换
                ZStack(alignment: .bottomLeading) {
                    Color.clear
                    Text(camera.activeLens == .wide ? "超广角 · 点按切换主摄" : "广角 · 点按切换主摄")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.55))
                        .cornerRadius(4)
                        .padding(6)
                }
                .frame(width: pipSize.width, height: pipSize.height)
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .stroke(.white.opacity(0.5), lineWidth: 1))
                .offset(x: pipOrigin.x, y: pipOrigin.y)
                .zIndex(2)
                .contentShape(Rectangle())
                .onTapGesture { camera.swapActiveLens() }
            }
        }
    }

    private var speedBadge: some View {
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

    private func placeholder(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "video.slash").font(.largeTitle)
            Text(text)
                .font(.subheadline).multilineTextAlignment(.center)
        }
        .foregroundColor(.secondary).padding()
    }

    // MARK: - 底部控制栏

    private var bottomBar: some View {
        HStack(spacing: 14) {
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
            .frame(width: 170)

            // LiDAR 开关
            modeToggle(
                title: camera.lidarSupported ? "LiDAR" : "LiDAR 不支持",
                systemImage: "dot.radiowaves.left.and.right",
                isOn: camera.lidarEnabled,
                enabled: camera.lidarSupported
            ) {
                camera.setLiDAREnabled(!camera.lidarEnabled)
            }

            // 多摄开关
            modeToggle(
                title: camera.multiCamSupported ? "多摄" : "多摄不支持",
                systemImage: "camera.on.rectangle",
                isOn: camera.multiCamEnabled,
                enabled: camera.multiCamSupported
            ) {
                camera.setMultiCamEnabled(!camera.multiCamEnabled)
            }

            // 识别模型切换（n 快 / s 更准 / m 最准最慢，即时生效并记忆）
            Menu {
                ForEach(DetectionModel.allCases) { model in
                    Button {
                        selectedModel = model
                        camera.detector.switchModel(model)
                    } label: {
                        if model == selectedModel {
                            Label("\(model.displayName) · \(model.note)", systemImage: "checkmark")
                        } else {
                            Text("\(model.displayName) · \(model.note)")
                        }
                    }
                }
            } label: {
                Label("模型 \(selectedModel.displayName.replacingOccurrences(of: "YOLOv8", with: ""))",
                      systemImage: "brain")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(24)
            }
            .foregroundColor(.white)

            // 前车过近提示音开关（默认开，记忆选择）
            modeToggle(
                title: "提示音",
                systemImage: collisionAlert.soundEnabled ? "bell.fill" : "bell.slash.fill",
                isOn: collisionAlert.soundEnabled,
                enabled: true
            ) {
                collisionAlert.soundEnabled.toggle()
            }

            Spacer()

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

    private func modeToggle(title: String, systemImage: String,
                            isOn: Bool, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.bold())
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(isOn ? Color.cyan.opacity(0.35) : Color.white.opacity(0.12))
                .cornerRadius(24)
        }
        .foregroundColor(isOn ? .cyan : .white)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private func formatTime(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
