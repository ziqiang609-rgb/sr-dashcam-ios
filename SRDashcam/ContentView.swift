import SwiftUI
import AVFoundation

/// 主界面（2.3，天神之眼风味竖屏）：
/// 全屏深色 SR 感知（SRView，银蓝本车+真实车道线+蓝色引导带）
/// + 顶部中央「SR 感知中」徽章 + 左上大号 GPS 车速 + 左右深色参数卡
/// + 右下摄像头小窗（PiP，点按切换大小、可隐藏）+ 底部按钮（含车机发送）。
///
/// 只做感知显示，不控制车辆；状态文案只写真实感知状态
/// （感知中 / 未检测到目标 / 前车偏近等），距离逐项标注实测 / 估算。
struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var location = LocationManager()
    @StateObject private var collisionAlert = CollisionAlerter()
    /// 车机发送（手机算力、车机显示），见 Sender.swift
    @StateObject private var sender = FrameSender()
    @State private var showSenderSettings = false
    @State private var detectorMessage: String? = "识别模型加载中…"
    /// 当前选择的识别模型（与 Detector 的 UserDefaults 记忆一致）
    @State private var selectedModel: DetectionModel = Detector.savedModel()
    /// 最近一帧推理耗时（毫秒）与检出数，供模型对比；0 表示尚无统计
    @State private var inferenceMs: Double = 0
    @State private var detectionCount: Int = 0
    @State private var showClips = false
    /// 摄像头小窗：是否显示、是否放大（隐藏只关预览，检测与录制继续）
    @State private var pipVisible = true
    @State private var pipLarge = false
    @Environment(\.scenePhase) private var scenePhase

    /// 界面版本号（与 project.yml MARKETING_VERSION 一致，屏幕上可见）
    private let appVersion = "2.3"
    /// 深色界面文字（天神之眼风味）
    private let ink = Color.white
    private let inkSoft = Color.white.opacity(0.62)
    private let cardBackground = Color.black.opacity(0.45)

    var body: some View {
        ZStack {
            // 全屏轨迹带背景（真实检测目标画在带上/带旁）
            SRView(detections: camera.detections,
                   lanes: camera.laneLines,
                   speedKmh: location.speedKmh,
                   alertLevel: collisionAlert.level)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                srBadge
                header
                cardsRow
                if collisionAlert.level != .none,
                   let dist = collisionAlert.nearestDistance {
                    alertBanner(distance: dist)
                }
                if sender.isSending {
                    senderBanner
                }
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        // 摄像头小窗：右下、底部按钮上方；点按预览切换大小，角上按钮隐藏
        .overlay(alignment: .bottomTrailing) {
            if pipVisible {
                cameraPiP
                    .padding(.trailing, 14)
                    .padding(.bottom, 200)
            } else {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { pipVisible = true }
                } label: {
                    Label("摄像头", systemImage: "video.fill")
                        .font(.caption.bold())
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(20)
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                }
                .foregroundColor(ink)
                .padding(.trailing, 14)
                .padding(.bottom, 200)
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
        // 前车过近预警：每帧检测 + 车速变化都重新评估（立即响应）
        .onReceive(camera.$detections) { detections in
            collisionAlert.evaluate(detections: detections, speedKmh: location.speedKmh)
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
        .sheet(isPresented: $showSenderSettings) {
            senderSettings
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

    // MARK: - 顶部中央徽章 / 车机发送

    /// 顶部中央「SR 感知中」徽章（模型加载/失败时如实换文案）
    private var srBadge: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(detectorMessage == nil ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(detectorMessage == nil ? "SR 感知中" : "SR 启动中")
                .font(.subheadline.bold())
                .foregroundColor(.white)
            Text("v\(appVersion)")
                .font(.caption.bold())
                .foregroundColor(Color.white.opacity(0.65))
        }
        .padding(.horizontal, 16).padding(.vertical, 7)
        .background(Color.black.opacity(0.50))
        .overlay(Capsule().stroke(Color(red: 0.25, green: 0.65, blue: 1).opacity(0.65),
                                  lineWidth: 1))
        .clipShape(Capsule())
        .shadow(color: Color(red: 0.1, green: 0.5, blue: 1).opacity(0.45), radius: 10, y: 2)
    }

    /// 车机发送横幅：配对码大字显示（车机端输入），状态如实显示
    private var senderBanner: some View {
        VStack(spacing: 2) {
            if let code = sender.pairingCode {
                Text("车机配对码")
                    .font(.caption.bold())
                    .foregroundColor(inkSoft)
                Text(code)
                    .font(.system(size: 46, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .kerning(6)
            }
            Text(sender.statusText)
                .font(.caption.bold())
                .foregroundColor(inkSoft)
        }
        .padding(.horizontal, 22).padding(.vertical, 10)
        .background(Color.black.opacity(0.55))
        .cornerRadius(20)
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(Color(red: 0.25, green: 0.65, blue: 1).opacity(0.55), lineWidth: 1))
    }

    /// 服务器地址设置（存 UserDefaults，未配置时发送按钮直接打开这里）
    private var senderSettings: some View {
        NavigationView {
            Form {
                Section(header: Text("车机发送服务器")) {
                    TextField("http://192.168.1.10:8080", text: $sender.baseURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Text(sender.isConfigured
                         ? "已配置。开启「车机发送」后，手机把感知帧推到该服务器，车机浏览器打开对应页面输入配对码显示。"
                         : "未配置：填写服务器地址后才能开启车机发送。地址需与手机同网可达（局域网 http 已放行本地网络）。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Section(header: Text("状态")) {
                    Text(sender.statusText).font(.subheadline)
                    if let code = sender.pairingCode {
                        Text("配对码 \(code)").font(.headline)
                    }
                }
            }
            .navigationTitle("车机发送设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showSenderSettings = false }
                }
            }
        }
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

    // MARK: - 左上：状态 + 大号车速

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(detectorMessage == nil ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                    Text(statusText)
                        .font(.subheadline.bold())
                        .foregroundColor(ink)
                    if inferenceMs > 0 {
                        Text("\(String(format: "%.0f", inferenceMs))ms")
                            .font(.subheadline)
                            .foregroundColor(inkSoft)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // GPS 真实车速，无定位显示 --
                    Text(location.speedKmh.map { String(format: "%.0f", $0) } ?? "--")
                        .font(.system(size: 84, weight: .bold, design: .rounded))
                        .foregroundColor(ink)
                    Text("km/h")
                        .font(.title3)
                        .foregroundColor(inkSoft)
                }
                HStack(spacing: 6) {
                    pill(location.speedKmh == nil ? "无定位 · 车速 --" : "GPS 车速")
                    pill(camera.laneLines.statusText)
                    pill("v\(appVersion) · 仅感知显示")
                }
            }
            Spacer()
        }
    }

    private var statusText: String {
        if let detectorMessage { return detectorMessage }
        if camera.detections.isEmpty { return "未检测到目标" }
        return "感知中"
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.caption.bold())
            .foregroundColor(ink)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color.black.opacity(0.45))
            .cornerRadius(14)
    }

    // MARK: - 左右参数卡

    private var cardsRow: some View {
        HStack(alignment: .top, spacing: 10) {
            leftCard
            Spacer(minLength: 40)
            rightCard
        }
    }

    /// 左卡：模型 / 推理耗时 / 检出数 / 感知模式（均为真实值）
    private var leftCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            cardRow(label: "模型", value: selectedModel.displayName)
            cardRow(label: "推理", value: inferenceMs > 0
                    ? "\(String(format: "%.0f", inferenceMs)) ms" : "--")
            cardRow(label: "检出", value: "\(detectionCount)")
            cardRow(label: "模式", value: modeText)
            cardRow(label: "车道线", value: camera.laneLines.statusText
                    .replacingOccurrences(of: "车道线", with: ""))
            if let message = detectorMessage ?? camera.modeMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.42))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("距离为估算时不能替代驾驶判断；本界面只显示感知，不控制车辆。")
                .font(.caption2)
                .foregroundColor(inkSoft)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 124, alignment: .leading)
        .padding(12)
        .background(cardBackground)
        .cornerRadius(18)
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    /// 右卡：本车道前车距离（实测/估算标注）+ 前车速估算
    private var rightCard: some View {
        VStack(alignment: .trailing, spacing: 7) {
            VStack(alignment: .trailing, spacing: 1) {
                Text("前车距离").font(.caption).foregroundColor(inkSoft)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(frontDistanceText)
                        .font(.title2.bold())
                        .foregroundColor(ink)
                    if collisionAlert.nearestDistance != nil {
                        Text(collisionAlert.nearestIsLiDAR ? "LiDAR实测" : "估算")
                            .font(.caption2.bold())
                            .foregroundColor(inkSoft)
                    }
                }
            }
            VStack(alignment: .trailing, spacing: 1) {
                Text("前车速（估算）").font(.caption).foregroundColor(inkSoft)
                Text(frontSpeedText)
                    .font(.title3.bold())
                    .foregroundColor(ink)
            }
            Text(frontStatusText)
                .font(.caption.bold())
                .foregroundColor(frontStatusColor)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 124, alignment: .trailing)
        .padding(12)
        .background(cardBackground)
        .cornerRadius(18)
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private func cardRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundColor(inkSoft)
            Text(value).font(.headline).foregroundColor(ink)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
    }

    private var modeText: String {
        if camera.lidarEnabled { return "LiDAR · 6m内实测" }
        if camera.multiCamEnabled { return "多摄 · 主摄\(camera.activeLens.rawValue)" }
        return "单摄 · 距离估算"
    }

    private var frontDistanceText: String {
        guard let dist = collisionAlert.nearestDistance else { return "--" }
        return collisionAlert.nearestIsLiDAR
            ? String(format: "%.1f m", dist)
            : "\(Int(dist)) m"
    }

    /// 前车速只能由「自车速 − 距离变化率」估算，算不出显示 --
    private var frontSpeedText: String {
        guard let estimate = collisionAlert.frontSpeedKmhEstimate else { return "--" }
        return "\(String(format: "%.0f", estimate)) km/h"
    }

    private var frontStatusText: String {
        if collisionAlert.nearestDistance == nil {
            return camera.detections.isEmpty ? "未检测到目标" : "未检测到本车道前车"
        }
        switch collisionAlert.level {
        case .danger: return "前车过近"
        case .warn: return "前车偏近"
        case .none: return "感知中 · 本车道前车"
        }
    }

    private var frontStatusColor: Color {
        switch collisionAlert.level {
        case .danger: return .red
        case .warn: return Color(red: 1.0, green: 0.72, blue: 0.25)
        case .none: return inkSoft
        }
    }

    private func alertBanner(distance: Double) -> some View {
        Text(collisionAlert.level == .danger
             ? "⚠️ 前车过近 \(String(format: "%.1f", distance))m\(collisionAlert.nearestIsLiDAR ? "·LiDAR实测" : "·估算")"
             : "前车偏近 \(String(format: "%.1f", distance))m\(collisionAlert.nearestIsLiDAR ? "·LiDAR实测" : "·估算")")
            .font(.subheadline.bold())
            .foregroundColor(.white)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(collisionAlert.level == .danger
                        ? Color.red.opacity(0.88)
                        : Color.orange.opacity(0.88))
            .cornerRadius(16)
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    // MARK: - 摄像头小窗 PiP

    private var pipSize: CGSize {
        pipLarge ? CGSize(width: 168, height: 299) : CGSize(width: 104, height: 185)
    }

    private var cameraPiP: some View {
        ZStack(alignment: .topTrailing) {
            // 预览 + 检测框；点按这一层切换小窗大小
            ZStack {
                Color.black
                mainPreview
                DetectionOverlay(detections: camera.detections)
            }
            .frame(width: pipSize.width, height: pipSize.height)
            .clipped()
            .cornerRadius(14)
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(.white.opacity(0.75), lineWidth: 1.5))
            .shadow(color: .black.opacity(0.30), radius: 10, y: 4)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) { pipLarge.toggle() }
            }

            // 隐藏小窗（只关预览，检测与录制继续）
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { pipVisible = false }
            } label: {
                Image(systemName: "eye.slash.fill")
                    .font(.caption.bold())
                    .padding(7)
                    .background(.black.opacity(0.55))
                    .foregroundColor(.white)
                    .clipShape(Circle())
            }
            .padding(6)
        }
        .frame(width: pipSize.width, height: pipSize.height)
    }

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

    /// 多摄双路预览（小窗内）：主摄铺满小窗，第二路小图嵌在左下，
    /// 点第二路小图切换主摄（检测+录制随主摄走）。
    /// 两路预览视图身份稳定，只改 frame/层级，不重复建连接。
    private var multiCamPreview: some View {
        GeometryReader { geo in
            let insetSize = CGSize(width: geo.size.width * 0.38,
                                   height: geo.size.width * 0.38 * 16 / 9)
            let insetOrigin = CGPoint(x: 6, y: geo.size.height - insetSize.height - 6)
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
                // 第二路小图边框 + 标签 + 点按切换主摄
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
    }

    // MARK: - 底部按钮（两排药丸，录制/锁定一屏可见）

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                // 录制
                Button {
                    camera.toggleRecording()
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(camera.isRecording ? Color.red : ink)
                            .frame(width: 15, height: 15)
                        Text(camera.isRecording
                             ? "录制中 \(formatTime(camera.recordingSeconds))"
                             : "开始录制")
                            .font(.headline)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(camera.isRecording
                                ? Color.red.opacity(0.30) : Color.white.opacity(0.14))
                    .cornerRadius(26)
                }
                .foregroundColor(camera.isRecording ? .red : ink)

                // 紧急锁定
                Button {
                    camera.lockCurrentSegment()
                } label: {
                    Label("紧急锁定", systemImage: "lock.fill")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .padding(.horizontal, 14).padding(.vertical, 13)
                        .background(Color.yellow.opacity(0.45))
                        .cornerRadius(26)
                }
                .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.30))
                .disabled(!camera.isRecording)
                .opacity(camera.isRecording ? 1 : 0.45)

                // 片段
                Button {
                    showClips = true
                } label: {
                    Label("片段 (\(camera.clips.count))", systemImage: "film.stack")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .padding(.horizontal, 14).padding(.vertical, 13)
                        .background(Color.white.opacity(0.14))
                        .cornerRadius(26)
                }
                .foregroundColor(ink)
            }

            HStack(spacing: 6) {
                // 分段时长（循环录制 1/2/3 分钟）
                Menu {
                    ForEach([1, 2, 3], id: \.self) { minutes in
                        Button {
                            camera.segmentMinutes = minutes
                        } label: {
                            if camera.segmentMinutes == minutes {
                                Label("\(minutes)分钟", systemImage: "checkmark")
                            } else {
                                Text("\(minutes)分钟")
                            }
                        }
                    }
                } label: {
                    compactLabel("\(camera.segmentMinutes)分钟", systemImage: "timer", isOn: false)
                }
                .foregroundColor(ink)

                // LiDAR 开关
                compactToggle(
                    title: camera.lidarSupported ? "LiDAR" : "LiDAR不支持",
                    systemImage: "dot.radiowaves.left.and.right",
                    isOn: camera.lidarEnabled,
                    enabled: camera.lidarSupported
                ) {
                    camera.setLiDAREnabled(!camera.lidarEnabled)
                }

                // 多摄开关
                compactToggle(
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
                    compactLabel("模型\(selectedModel.displayName.replacingOccurrences(of: "YOLOv8", with: ""))",
                                 systemImage: "brain", isOn: false)
                }
                .foregroundColor(ink)

                // 前车过近提示音开关（默认开，记忆选择）
                compactToggle(
                    title: "提示音",
                    systemImage: collisionAlert.soundEnabled ? "bell.fill" : "bell.slash.fill",
                    isOn: collisionAlert.soundEnabled,
                    enabled: true
                ) {
                    collisionAlert.soundEnabled.toggle()
                }
            }

            // 车机发送：开关 + 状态 + 服务器地址设置
            HStack(spacing: 6) {
                compactToggle(
                    title: sender.isSending ? "车机发送中" : "车机发送",
                    systemImage: "antenna.radiowaves.left.and.right",
                    isOn: sender.isSending,
                    enabled: true
                ) {
                    if sender.isSending {
                        sender.stop()
                    } else if sender.isConfigured {
                        feedSender()
                        sender.start()
                    } else {
                        showSenderSettings = true
                    }
                }
                .frame(width: 132)
                Text(sender.isSending
                     ? sender.statusText
                     : (sender.isConfigured ? "车机显示 SR 界面" : "未配置服务器地址"))
                    .font(.caption.bold())
                    .foregroundColor(inkSoft)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    showSenderSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape.fill")
                        .font(.caption.bold())
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(Color.white.opacity(0.14))
                        .cornerRadius(20)
                }
                .foregroundColor(ink)
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.45))
        .cornerRadius(24)
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    }

    private func compactLabel(_ title: String, systemImage: String, isOn: Bool) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(isOn ? Color.cyan.opacity(0.50) : Color.white.opacity(0.14))
            .cornerRadius(20)
    }

    private func compactToggle(title: String, systemImage: String,
                               isOn: Bool, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            compactLabel(title, systemImage: systemImage, isOn: isOn)
        }
        .foregroundColor(isOn ? Color.white : ink)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func formatTime(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
