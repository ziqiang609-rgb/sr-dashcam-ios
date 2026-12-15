import SwiftUI
import AVKit
import Photos

struct ClipsView: View {
    @ObservedObject var camera: CameraManager
    @Environment(\.dismiss) private var dismiss
    @State private var playing: Clip?
    @State private var shareItem: ShareItem?
    @State private var toast: String?

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        NavigationStack {
            List {
                if camera.clips.isEmpty {
                    Text("还没有录制片段").foregroundColor(.secondary)
                }
                ForEach(camera.clips) { clip in
                    HStack {
                        Image(systemName: clip.locked ? "lock.fill" : "film")
                            .foregroundColor(clip.locked ? .yellow : .secondary)
                        VStack(alignment: .leading) {
                            Text(clip.fileName).font(.subheadline)
                            Text("\(formatDate(clip.createdAt)) · \(formatDuration(clip.duration)) · \(formatSize(clip.sizeBytes))")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button { playing = clip } label: { Image(systemName: "play.circle") }
                        Button { saveToPhotos(clip) } label: { Image(systemName: "square.and.arrow.down") }
                        Button { shareItem = ShareItem(url: clip.url) } label: { Image(systemName: "square.and.arrow.up") }
                    }
                    .swipeActions(edge: .leading) {
                        Button(clip.locked ? "解锁" : "锁定") { camera.toggleLock(clip) }
                            .tint(.yellow)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("删除", role: .destructive) { camera.deleteClip(clip) }
                    }
                }
            }
            .navigationTitle("行车记录片段")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $playing) { clip in
                VideoPlayer(player: AVPlayer(url: clip.url))
                    .ignoresSafeArea()
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
            .alert("提示", isPresented: Binding(get: { toast != nil },
                                              set: { if !$0 { toast = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(toast ?? "") }
        }
    }

    private func saveToPhotos(_ clip: Clip) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { toast = "没有相册权限，请到系统设置里允许添加照片。" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: clip.url)
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    toast = success ? "已保存到相册" : "保存失败：\(error?.localizedDescription ?? "未知错误")"
                }
            }
        }
    }

    private func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        return fmt.string(from: date)
    }
    private func formatDuration(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
    private func formatSize(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
