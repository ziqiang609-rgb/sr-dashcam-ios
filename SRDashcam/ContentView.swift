import SwiftUI
import AVFoundation

/// 主界面（2.5，横屏 AR 行车记录仪）：
/// 横屏全屏道路实景为底，UI 小而贴边——顶部两条细信息栏 + 橙色预警
/// 横幅、左侧两个小圆形仪表、右下青色 GPS 车速表、底部一排小工具栏；
/// 每个目标正上方黑色小标签「轿车·19km/h·20m」，本车道梯形安全区
/// 红/黄/青绿分段铺在路面（仅双侧车道线真实检出时），预警时红框闪烁。
/// 模型切换 / 分段 / LiDAR / 多摄 / 提示音 / 车机发送收进设置面板。
///
/// 只做感知显示，不控制车辆；车速与距离为估算时如实标注
/// （LiDAR 近距实测单独标注），算不出显示 --，不编造。
/// 仅识别车辆 / 行人 / 交通灯，无通用交通标识识别。
struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var location = LocationManager()
    @StateObject private var collisionAlert = CollisionAlerter()
    /// 逐目标对方车速估算（AR 标签用），见 CollisionAlert.swift
    @StateObject private var speedEstimator = TargetSpeedEstimator()
    /// 车机发送（手机算力、车机显示），见 Sender.swift
    @StateObject private var sender = FrameSender()
    @State private var showSettings = false
    @State private var detectorMessage: String? = "识别模型加载中…"
    /// 当前选择的识别模型（与 Detector 的 UserDefaults 记忆一致）
    @State private var selectedModel: DetectionModel = Detector.savedModel()
    /// 最近一帧推理耗时（毫秒）与检出数，供模型对比；0 表示尚无统计
    @State private var inferenceMs: Double = 0
    @State private var detectionCount: Int = 0
    @State private var showClips = false
    @Environment(\.scenePhase) private var scenePhase

    /// 界面版本号（与 project.yml MARKETING_VERSION 一致，顶部信息栏可见）
    private let appVersion = "2.5"
    private let ink = Color.white
    private let inkSoft = Color.white.opacity(0.68)
    private let cyan = Color(red: 0.15, green: 0.85, blue: 0.95)

    var body: some View {
        ZStack {
            // 横屏全屏道路实景（多摄时第二路小窗贴右上，点按切换主摄）
            mainPreview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipped()
                .ignoresSafeArea()

            // 车道梯形安全区 + 预警红框闪烁（与实景同映射）
            AROverlayView(lanes: camera.laneLines,
                          alertActive: currentAlert != nil)
                .ignoresSafeArea()

            // 检测框 + AR 标签
            DetectionOverlay(detections: camera.detections,
                             speedEstimates: speedEstimator.estimates)
                .ignoresSafeArea()

            // 贴边 UI：顶部细栏 / 预警横幅 / 底部工具栏
            VStack(spacing: 0) {
                topBarPrimary
                topBarSecondary
                if let alert = currentAlert {
                    alertBanner(text: alert)
                }
                Spacer()
                bottomToolbar
            }
            .ignoresSafeArea(.container, edges: [.top, .bottom])
        }
        // 左侧两个小圆形仪表：最近目标距离 / 前车速估算，贴左边缘
        .overlay(alignment: .leading) {
            VStack(spacing: 8) {
                nearestGauge
                frontSpeedGauge
            }
            .padding(.leading, 8)
            .offset(y: -14)
        }
        // 右下青色圆形 GPS 车速表（无定位显示 --）
        .overlay(alignment: .bottomTrailing) {
            speedGauge
                .padding(.trailing, 10)
                .padding(.bottom, 56)
        }
        // 车机发送中：配对码小条贴左下（工具栏上方），车机端照此输入
        .overlay(alignment: .bottomLeading) {
            if sender.isSending {
                senderChip
                    .padding(.leading, 10)
                    .padding(.bottom, 56)
            }
        }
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
            sender.stop()
        }
        // 预警与逐目标车速估算：每帧检测都重新评估（立即响应）
        .onReceive(camera.$detections) { detections in
            collisionAlert.evaluate(detections: detections, speedKmh: location.speedKmh)
            speedEstimator.update(detections: detections, speedKmh: location.speedKmh)
            feedSender()
        }
        .onReceive(location.$speedKmh) { speed in
            collisionAlert.evaluate(detections: camera.detections, speedKmh: speed)
            feedSender()
        }
        .onChange(of: camera.laneLines) { _ in feedSender() }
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
        .sheet(isPresented: $showSettings) {
            settingsSheet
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

    // MARK: - 预警判定（橙色横幅 + 红框闪烁共用）

    /// 当前预警文案（带距离与实测/估算标注）；无预警为 nil。
    /// 优先级：前车过近 > 前方行人 > 保持车距 > 侧方车辆。
    private var currentAlert: String? {
        if collisionAlert.level == .danger,
           let dist = collisionAlert.nearestDistance {
            return "前车过近 · 保持车距 \(frontDistanceText(dist))"
        }
        if let ped = camera.detections
            .filter({ $0.classId == 0 && abs($0.srPoint.x) < 2.5 && $0.distance < 20 })
            .min(by: { $0.distance < $1.distance }) {
            return "注意前方行人 \(distanceText(ped))"
        }
        if collisionAlert.level == .warn,
           let dist = collisionAlert.nearestDistance {
            return "保持车距 \(frontDistanceText(dist))"
        }
        if let side = camera.detections
            .filter({ $0.isVehicle && !$0.inOwnLane && $0.srPoint.y > 0 && $0.distance < 12 })
            .min(by: { $0.distance < $1.distance }) {
            return "注意侧方车辆 \(distanceText(side))"
        }
        return nil
    }

    private func frontDistanceText(_ dist: Double) -> String {
        collisionAlert.nearestIsLiDAR
            ? String(format: "%.1fm·LiDAR实测", dist)
            : "\(Int(dist.rounded()))m·估算"
    }

    private func distanceText(_ det: Detection) -> String {
        det.distanceSource == .lidar
            ? String(format: "%.1fm·LiDAR实测", det.distance)
            : "\(Int(det.distance.rounded()))m·估算"
    }

    private func alertBanner(text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .bold))
            Text(text)
                .font(.system(size: 13, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundColor(.white)
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .background(Color.orange.opacity(0.92))
    }

    // MARK: - 顶部两条细信息栏

    /// 第一栏：时钟 / GPS / 录制状态 / 版本
    private var topBarPrimary: some View {
        HStack(spacing: 12) {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                Text(timeline.date, format: .dateTime.hour().minute().second())
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
            }
            HStack(spacing: 4) {
                Image(systemName: location.coordinate == nil
                      ? "location.slash.fill" : "location.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(gpsText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            HStack(spacing: 4) {
                Circle()
                    .fill(camera.isRecording ? Color.red : Color.white.opacity(0.35))
                    .frame(width: 7, height: 7)
                Text(camera.isRecording
                     ? "录制中 \(formatTime(camera.recordingSeconds))"
                     : "未录制")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(camera.isRecording ? .red : inkSoft)
            }
            Spacer()
            Text("SR行车记录仪 v\(appVersion) · 仅感知显示")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(inkSoft)
                .lineLimit(1)
        }
        .foregroundColor(ink)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color.black.opacity(0.55))
    }

    private var gpsText: String {
        guard let coordinate = location.coordinate else { return "GPS 无定位" }
        return String(format: "GPS %.5f, %.5f",
                      coordinate.latitude, coordinate.longitude)
    }

    /// 第二栏：感知状态 / 目标数 / 车道线状态 / 模型与模式 / 估算图例
    private var topBarSecondary: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Circle()
                    .fill(detectorMessage == nil ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text("目标 \(detectionCount)")
                .font(.system(size: 11, weight: .semibold))
            Text(camera.laneLines.statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(camera.laneLines.isEmpty ? inkSoft : cyan)
            Text("\(selectedModel.displayName)"
                 + (inferenceMs > 0 ? " \(String(format: "%.0f", inferenceMs))ms" : "")
                 + " · \(modeText)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(inkSoft)
                .lineLimit(1)
            if let message = camera.modeMessage {
                Text(message)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.42))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer()
            Text("标签车速/距离为估算 · LiDAR近距标注实测")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(inkSoft)
                .lineLimit(1)
        }
        .foregroundColor(ink)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(Color.black.opacity(0.45))
    }

    private var statusText: String {
        if let detectorMessage { return detectorMessage }
        if camera.detections.isEmpty { return "未检测到目标" }
        return "感知中"
    }

    private var modeText: String {
        if camera.lidarEnabled { return "LiDAR" }
        if camera.multiCamEnabled { return "多摄·\(camera.activeLens.rawValue)" }
        return "单摄"
    }

    // MARK: - 左侧圆形小仪表 / 右下车速表

    private var nearestGauge: some View {
        let nearest = camera.detections.min(by: { $0.distance < $1.distance })
        return gaugeCircle(
            title: "最近目标",
            value: nearest.map {
                $0.distanceSource == .lidar
                    ? String(format: "%.1f", $0.distance)
                    : "\(Int($0.distance.rounded()))"
            } ?? "--",
            unit: "m",
            sub: nearest.map { $0.distanceSource == .lidar ? "LiDAR实测" : "估算" } ?? "无目标",
            ring: cyan)
    }

    private var frontSpeedGauge: some View {
        gaugeCircle(
            title: "前车速",
            value: collisionAlert.frontSpeedKmhEstimate
                .map { "\(Int($0.rounded()))" } ?? "--",
            unit: "km/h",
            sub: "估算",
            ring: Color.white.opacity(0.75))
    }

    private func gaugeCircle(title: String, value: String, unit: String,
                             sub: String, ring: Color) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(inkSoft)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundColor(ink)
                Text(unit)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(inkSoft)
            }
            Text(sub)
                .font(.system(size: 8, weight: .semibold))
                .foregroundColor(inkSoft)
        }
        .frame(width: 66, height: 66)
        .background(Color.black.opacity(0.55))
        .clipShape(Circle())
        .overlay(Circle().stroke(ring.opacity(0.85), lineWidth: 2))
    }

    private var speedGauge: some View {
        VStack(spacing: 0) {
            Text(location.speedKmh.map { "\(Int($0.rounded()))" } ?? "--")
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundColor(cyan)
            Text("km/h · GPS")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(inkSoft)
        }
        .frame(width: 80, height: 80)
        .background(Color.black.opacity(0.55))
        .clipShape(Circle())
        .overlay(Circle().stroke(cyan.opacity(0.9), lineWidth: 3))
    }

    // MARK: - 全屏预览（单摄 / 多摄 / LiDAR）

    @ViewBuilder
    private var mainPreview: some View {
        if camera.lidarEnabled {
            if let image = camera.lidar.previewImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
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

    /// 多摄双路预览：主摄铺满全屏，第二路小窗（16:9）贴右上、信息栏下方，
    /// 点小窗切换主摄（检测+录制随主摄走）。
    /// 两路预览视图身份稳定，只改 frame/层级，不重复建连接。
    private var multiCamPreview: some View {
        GeometryReader { geo in
            let insetSize = CGSize(width: 168, height: 168 * 9 / 16)
            let insetOrigin = CGPoint(x: geo.size.width - insetSize.width - 10, y: 80)
            ZStack(alignment: .topLeading) {
                CameraPreview(session: camera.session, previewLayer: camera.widePreviewLayer)
                    .id("wide-\(camera.sessionGeneration)")
                    .frame(width: camera.activeLens == .wide ? geo.size.width : insetSize.width,
                           height: camera.activeLens == .wide ? geo.size.height : insetSize.height)
                    .offset(x: camera.activeLens == .wide ? 0 : insetOrigin.x,
                            y: camera.activeLens == .wide ? 0 : insetOrigin.y)
                    .zIndex(camera.activeLens == .wide ? 0 : 1)
                CameraPreview(session: camera.session, previewLayer: camera.ultraWidePreviewLayer)
                    .id("ultra-\(camera.sessionGeneration)")
                    .frame(width: camera.activeLens == .ultraWide ? geo.size.width : insetSize.width,
                           height: camera.activeLens == .ultraWide ? geo.size.height : insetSize.height)
                    .offset(x: camera.activeLens == .ultraWide ? 0 : insetOrigin.x,
                            y: camera.activeLens == .ultraWide ? 0 : insetOrigin.y)
                    .zIndex(camera.activeLens == .ultraWide ? 0 : 1)
                // 第二路小窗边框 + 标签 + 点按切换主摄
                ZStack(alignment: .bottomLeading) {
                    Color.clear
                    Text(camera.activeLens == .wide ? "超广角" : "广角")
                        .font(.caption2.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.55))
                        .cornerRadius(4)
                        .padding(4)
                }
                .frame(width: insetSize.width, height: insetSize.height)
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(.white.opacity(0.6), lineWidth: 1))
                .offset(x: insetOrigin.x, y: insetOrigin.y)
                .zIndex(2)
                .contentShape(Rectangle())
                .onTapGesture { camera.swapActiveLens() }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "video.slash").font(.title2)
            Text(text)
                .font(.caption).multilineTextAlignment(.center)
        }
        .foregroundColor(.white.opacity(0.75)).padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    // MARK: - 底部一排小工具栏

    private var bottomToolbar: some View {
        HStack(spacing: 8) {
            // 录制
            Button {
                camera.toggleRecording()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                    Text(camera.isRecording
                         ? "录制中 \(formatTime(camera.recordingSeconds))"
                         : "录制")
                        .font(.system(size: 12, weight: .bold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(camera.isRecording
                            ? Color.red.opacity(0.40) : Color.white.opacity(0.14))
                .cornerRadius(16)
            }
            .foregroundColor(camera.isRecording ? .red : ink)

            // 紧急锁定
            toolbarButton(title: "锁定", systemImage: "lock.fill",
                          tint: Color(red: 1.0, green: 0.85, blue: 0.30),
                          enabled: camera.isRecording) {
                camera.lockCurrentSegment()
            }

            // 片段
            toolbarButton(title: "片段 (\(camera.clips.count))",
                          systemImage: "film.stack", tint: ink, enabled: true) {
                showClips = true
            }

            // 车机发送开关（地址与状态在设置面板）
            toolbarButton(title: sender.isSending ? "发送中" : "车机发送",
                          systemImage: "antenna.radiowaves.left.and.right",
                          tint: sender.isSending ? cyan : ink, enabled: true) {
                if sender.isSending {
                    sender.stop()
                } else if sender.isConfigured {
                    feedSender()
                    sender.start()
                } else {
                    showSettings = true
                }
            }

            Spacer()

            // 设置（模型切换等收进面板）
            toolbarButton(title: "设置", systemImage: "gearshape.fill",
                          tint: ink, enabled: true) {
                showSettings = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .padding(.bottom, 8)  // 避开横屏底部 Home 指示条
        .background(Color.black.opacity(0.60))
    }

    private func toolbarButton(title: String, systemImage: String, tint: Color,
                               enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .bold))
                .lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.white.opacity(0.14))
                .cornerRadius(16)
        }
        .foregroundColor(tint)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    /// 车机发送配对码小条
    private var senderChip: some View {
        HStack(spacing: 8) {
            if let code = sender.pairingCode {
                Text("配对码 \(code)")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundColor(cyan)
            }
            Text(sender.statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(inkSoft)
                .lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.black.opacity(0.60))
        .cornerRadius(14)
    }

    /// 把最新感知快照喂给发送器（发送器内部节流约 400ms 推一帧）
    private func feedSender() {
        sender.update(snapshot: FrameSender.Snapshot(
            speedKmh: location.speedKmh,
            modelName: selectedModel.displayName,
            inferenceMs: inferenceMs > 0 ? inferenceMs : nil,
            detections: camera.detections,
            lanes: camera.laneLines))
    }

    // MARK: - 设置面板（模型 / 分段 / 模式 / 提示音 / 车机发送）

    private var settingsSheet: some View {
        NavigationView {
            Form {
                Section(header: Text("识别模型"),
                        footer: Text("当前推理 \(inferenceMs > 0 ? String(format: "%.0f ms", inferenceMs) : "--") · 检出 \(detectionCount)。仅识别车辆 / 行人 / 交通灯，无通用交通标识识别。")) {
                    ForEach(DetectionModel.allCases) { model in
                        Button {
                            selectedModel = model
                            camera.detector.switchModel(model)
                        } label: {
                            HStack {
                                Text("\(model.displayName) · \(model.note)")
                                    .foregroundColor(.primary)
                                Spacer()
                                if model == selectedModel {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }

                Section(header: Text("行车记录")) {
                    Picker("循环分段", selection: $camera.segmentMinutes) {
                        ForEach([1, 2, 3], id: \.self) { minutes in
                            Text("\(minutes)分钟").tag(minutes)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section(header: Text("感知模式"),
                        footer: Text("LiDAR 与多摄互斥（同一颗广角不能多方占用）。切换时录制中的片段先保存，新模式自动开新段。")) {
                    Toggle(camera.lidarSupported ? "LiDAR 测距（6m内实测）" : "LiDAR 不支持（本机无 LiDAR）",
                           isOn: Binding(get: { camera.lidarEnabled },
                                         set: { camera.setLiDAREnabled($0) }))
                        .disabled(!camera.lidarSupported)
                    Toggle(camera.multiCamSupported ? "多摄（广角+超广角，点小窗切主摄）" : "多摄不支持（本机不支持）",
                           isOn: Binding(get: { camera.multiCamEnabled },
                                         set: { camera.setMultiCamEnabled($0) }))
                        .disabled(!camera.multiCamSupported)
                    if let message = camera.modeMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                Section(header: Text("预警")) {
                    Toggle("前车过近提示音", isOn: $collisionAlert.soundEnabled)
                }

                Section(header: Text("车机发送"),
                        footer: Text("开启后手机把感知帧推到该服务器，车机浏览器打开对应页面输入配对码显示。地址需与手机同网可达（局域网 http 已放行本地网络）。")) {
                    Toggle("车机发送", isOn: Binding(
                        get: { sender.isSending },
                        set: { on in
                            if on {
                                if sender.isConfigured {
                                    feedSender()
                                    sender.start()
                                }
                                // 未配置时不开启，先在下方填地址（状态行会提示）
                            } else {
                                sender.stop()
                            }
                        }))
                    TextField("http://192.168.1.10:8080", text: $sender.baseURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Text(sender.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if let code = sender.pairingCode {
                        Text("配对码 \(code)")
                            .font(.headline)
                    }
                }

                Section(header: Text("说明")) {
                    Text("v\(appVersion) 横屏 AR 界面，界面锁定 landscapeRight 方向横放使用（反向横放画面会上下颠倒）。目标标签的车速与距离为估算（LiDAR 近距实测单独标注），算不出显示 --；梯形安全区仅在双侧车道线真实检出时绘制。本界面只显示感知，不控制车辆，不能替代驾驶判断。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showSettings = false }
                }
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
