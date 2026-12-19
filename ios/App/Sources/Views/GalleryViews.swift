import AVKit
import ImageIO
import SwiftUI
import UIKit
import KanbanCore

// タスクの成果物のギャラリー（PC の「ギャラリー」タブと同じ gallery:list・gallery:read。ADR 0007・0012）。
// 中身は画面が持つだけで、端末には保存しない（動画は再生のあいだだけ一時ファイルにし、閉じたら消す）。

/// タスクの詳細の「ギャラリー」
struct GalleryPane: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var items: [GalleryItem]?
    @State private var truncated = false
    @State private var loading = false
    @State private var kind: GalleryKind?
    @State private var opened: GalleryItem?

    private var shown: [GalleryItem] {
        guard let items else { return [] }
        guard let kind else { return items }
        return items.filter { $0.kind == kind }
    }

    var body: some View {
        Group {
            if !model.allows("gallery:list") {
                ContentUnavailableView {
                    Label("ギャラリーを見られません", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text("PC の Worktree Kanban が古いため、QR コード（Cloudflare 経由）ではギャラリーを読めません。PC のアプリを新しくするか、SSH でつないでください。")
                }
            } else if let items {
                if items.isEmpty {
                    ContentUnavailableView("このタスクにはまだ成果物がありません", systemImage: "photo.on.rectangle", description: Text("画像・GIF・動画・エージェントが撮った画面が、ここに並びます。"))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            filterBar
                            if shown.isEmpty {
                                Text("この種類の成果物はありません").font(.footnote).foregroundStyle(.secondary).padding(.top, 24).frame(maxWidth: .infinity)
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                                ForEach(shown) { item in
                                    Button { opened = item } label: { GalleryThumb(item: item) }
                                        .buttonStyle(.plain)
                                        .accessibilityIdentifier("galleryItem")
                                }
                            }
                            if truncated {
                                Text("成果物が多いため、新しいものから一部だけを出しています。").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(12)
                    }
                }
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("ギャラリーを読めません", systemImage: "wifi.slash", description: Text("つながると読み込みます。成果物は保存しません。"))
            }
        }
        .refreshable { await load() }
        .task(id: "\(model.canOperate)-\(card.finishedAt)-\(card.status.rawValue)") { await load() }
        .fullScreenCover(item: $opened) { item in
            GalleryViewer(items: shown, start: item)
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(nil, String(localized: "すべて"))
                chip(.image, String(localized: "画像"))
                chip(.gif, "GIF")
                chip(.video, String(localized: "動画"))
                chip(.screen, String(localized: "画面"))
            }
        }
    }

    private func chip(_ k: GalleryKind?, _ title: String) -> some View {
        let n = k == nil ? (items?.count ?? 0) : (items?.filter { $0.kind == k }.count ?? 0)
        return Button {
            kind = k
        } label: {
            Text(verbatim: "\(title) \(n)")
                .font(.caption.weight(kind == k ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(kind == k ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(n == 0 && k != nil)
    }

    private func load() async {
        guard model.canOperate, model.allows("gallery:list") else { return }
        loading = true
        defer { loading = false }
        let id = card.id
        guard let r = await model.fetch({ try await $0.galleryList(cardId: id) }) else { return }
        items = r.items
        truncated = r.truncated
    }
}

/// 一覧の1マス（画像は縮小して出す。動画は中身を読まずに印だけ）
struct GalleryThumb: View {
    @Environment(AppModel.self) private var model
    let item: GalleryItem
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(Color(.secondarySystemFill))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if item.kind == .video || failed {
                Image(systemName: item.kind == .video ? "play.rectangle.fill" : "photo")
                    .font(.title)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if item.kind != .image {
                Text(verbatim: badge)
                    .font(.caption2.bold())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white)
                    .padding(4)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel(Text(verbatim: item.name))
        .task(id: item.id) {
            guard item.kind != .video, image == nil else { return }
            if let m = await model.galleryMedia(item.id, quietly: true), let data = m.data {
                image = GalleryImages.thumbnail(data, maxPixel: 320)
                failed = image == nil
            } else {
                failed = true
            }
        }
    }

    private var badge: String {
        switch item.kind {
        case .gif: return "GIF"
        case .video: return String(localized: "動画")
        case .screen: return String(localized: "画面")
        case .image: return ""
        }
    }
}

/// 全画面で1つずつ見る（左右にめくる）
struct GalleryViewer: View {
    @Environment(\.dismiss) private var dismiss
    let items: [GalleryItem]
    @State private var current: String

    init(items: [GalleryItem], start: GalleryItem) {
        self.items = items.isEmpty ? [start] : items
        _current = State(initialValue: start.id)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $current) {
                ForEach(items) { item in
                    GalleryPage(item: item).tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
            .background(Color.black)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }.accessibilityIdentifier("closeGallery")
                }
                ToolbarItem(placement: .principal) {
                    if let i = items.firstIndex(where: { $0.id == current }) {
                        Text(verbatim: "\(i + 1) / \(items.count)").font(.subheadline.monospacedDigit())
                    }
                }
            }
        }
    }
}

/// 1つ分（画像・GIF・動画・大きすぎるとき）
struct GalleryPage: View {
    @Environment(AppModel.self) private var model
    let item: GalleryItem
    @State private var media: GalleryMedia?
    @State private var failed = false
    @State private var videoURL: URL?
    @State private var player: AVPlayer?
    @State private var scale: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                content
            }
            info
        }
        .task(id: item.id) { await load() }
        .onDisappear { removeVideo() }
    }

    @ViewBuilder private var content: some View {
        if let media {
            if media.tooBig {
                ContentUnavailableView {
                    Label("大きすぎるので読み込みません", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(media.size), countStyle: .file)) あります。PC のギャラリーで見てください。")
                }
                .foregroundStyle(.white)
            } else if media.kind == .video || media.mediaType.hasPrefix("video/") {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView().tint(.white)
                }
            } else if media.kind == .gif || media.mediaType == "image/gif", let data = media.data {
                AnimatedImageView(data: data)
            } else if let data = media.data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnifyGesture().onChanged { scale = max(1, min(5, $0.magnification)) }.onEnded { _ in withAnimation { if scale < 1.2 { scale = 1 } } })
                    .onTapGesture(count: 2) { withAnimation { scale = scale > 1 ? 1 : 2.5 } }
            } else {
                unreadable
            }
        } else if failed {
            unreadable
        } else {
            ProgressView().tint(.white)
        }
    }

    private var unreadable: some View {
        ContentUnavailableView("この成果物を読めません", systemImage: "photo.badge.exclamationmark", description: Text("つながっているか確かめて、もう一度開いてください。"))
            .foregroundStyle(.white)
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: item.name).font(.subheadline.bold()).lineLimit(1)
            HStack(spacing: 8) {
                if !item.path.isEmpty, item.path != item.name { Text(verbatim: item.path).lineLimit(1).truncationMode(.middle) }
                if item.at > 0 { Text(Date(timeIntervalSince1970: item.at / 1000), format: .dateTime.month().day().hour().minute()) }
                if let s = item.size { Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(s), countStyle: .file)) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func load() async {
        guard media == nil else { return }
        guard let m = await model.galleryMedia(item.id, quietly: false) else {
            failed = true
            return
        }
        media = m
        if (m.kind == .video || m.mediaType.hasPrefix("video/")), let data = m.data {
            // AVPlayer はファイルか URL から再生するので、見ているあいだだけ一時ファイルにする
            let ext = m.mediaType.split(separator: "/").last.map(String.init) ?? "mp4"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("gallery-\(UUID().uuidString).\(ext == "quicktime" ? "mov" : ext)")
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                videoURL = url
                player = AVPlayer(url: url)
            } catch {
                failed = true
            }
        }
    }

    private func removeVideo() {
        player?.pause()
        player = nil
        if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
        videoURL = nil
    }
}

/// GIF を動かして出す（SwiftUI の Image は1枚目しか出さないため）
struct AnimatedImageView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        v.image = GalleryImages.animated(data)
        return v
    }

    func updateUIView(_ v: UIImageView, context: Context) {}
}

enum GalleryImages {
    /// 縮小した画像（一覧のマス用。大きい画像をそのまま持たない）
    static func thumbnail(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// GIF のコマを並べた動く画像（コマが多すぎるものは先頭の 300 コマまで）
    static func animated(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let count = min(CGImageSourceGetCount(src), 300)
        guard count > 1 else { return UIImage(data: data) }
        var frames: [UIImage] = []
        var duration = 0.0
        for i in 0..<count {
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            frames.append(UIImage(cgImage: cg))
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let d = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += d < 0.02 ? 0.1 : d
        }
        return frames.count > 1 ? UIImage.animatedImage(with: frames, duration: duration) : frames.first
    }
}
