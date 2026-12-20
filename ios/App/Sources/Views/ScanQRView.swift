import AVFoundation
import SwiftUI
import VisionKit
import KanbanCore

/// PC の「スマホから使う」に出る QR コードを読み取ってつなぐ（Cloudflare 経由）。
/// カメラが使えないとき（シミュレーター・許可なし）は、URL とコードを貼ってつなぐ
struct ScanQRView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// この接続先の URL を新しいものに替える（Quick Tunnel の URL が変わったとき。トークンの入れ直しの画面から）
    var replacing: String?

    @State private var camera: CameraState = .checking
    @State private var working = false
    @State private var failure: String?
    @State private var notOurs = false
    @State private var manualURL = ""
    @State private var manualCode = ""
    @State private var showManual = false
    /// どの PC か分からない（目印の無い前の版の PC の QR か、目印の無い前の版で足した接続先がある）ときに、置き換えるか新しく足すかを聞いている間の QR
    @State private var asking: MobilePairLink?
    @State private var candidates: [ConnectionProfile] = []

    enum CameraState { case checking, ready, denied, unsupported }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    cameraArea
                        .frame(height: 300)
                        .listRowInsets(EdgeInsets())
                } footer: {
                    Text("PC の Worktree Kanban で「スマホから使う」を開き、出ている QR コードを映してください。コードは 1 回だけ、10 分まで使えます。")
                }
                if notOurs {
                    Section {
                        Label("Worktree Kanban の「スマホから使う」の QR コードではありません", systemImage: "questionmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                if working {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("つないでいます…")
                        }
                    }
                }
                if let failure {
                    Section {
                        Text(verbatim: failure)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("qrError")
                    } header: {
                        Text("つなげませんでした")
                    }
                }
                Section {
                    DisclosureGroup("読み取れないとき（URL とコードを入れる）", isExpanded: $showManual) {
                        TextField("URL（https://….trycloudflare.com）", text: $manualURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .accessibilityIdentifier("tunnelURL")
                        TextField("コード（8文字）", text: $manualCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.title3.monospaced())
                            .accessibilityIdentifier("tunnelCode")
                        Button("つなぐ") { connect(manualLink) }
                            .disabled(working || manualLink == nil)
                            .accessibilityIdentifier("tunnelConnect")
                    }
                } footer: {
                    Text("URL とコードは、PC の「スマホから使う」の QR コードの横に出ています。")
                }
                Section {
                    Text("QR コードでつなぐと、Cloudflare Tunnel を通るので、外出先でも Tailscale なしで使えます。マージ・PR の作成・完了もできます（PC の Worktree Kanban が古いときは、PC で行うか、SSH でつなぎます）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("QR コードでつなぐ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() }.disabled(working) }
            }
        }
        .interactiveDismissDisabled(working)
        .task { await checkCamera() }
        .confirmationDialog(
            "前の接続先を置き換えますか？",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible,
            presenting: asking
        ) { link in
            ForEach(candidates) { p in
                Button("「\(p.displayName)」を置き換える") {
                    asking = nil
                    start(link, replacing: p.id)
                }
            }
            Button("新しく足す") {
                asking = nil
                start(link, replacing: nil)
            }
            Button("キャンセル", role: .cancel) { asking = nil }
        } message: { _ in
            Text("どの PC の接続先か分からないものがあります（前の版の PC のアプリ・前の版で足した接続先）。同じ PC なら、前の接続先を置き換えると一覧が増えません。")
        }
    }

    @ViewBuilder private var cameraArea: some View {
        switch camera {
        case .checking:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            QRScanner(paused: working || asking != nil) { text in found(text) }
                .accessibilityLabel(Text("QR コードを読み取るカメラ"))
        case .denied:
            VStack(spacing: 12) {
                Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.secondary)
                Text("カメラの使用が許可されていません。設定アプリで許可するか、下の「読み取れないとき」から URL とコードを入れてください。")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                Button("設定を開く") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unsupported:
            VStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder").font(.largeTitle).foregroundStyle(.secondary)
                Text("この端末ではカメラで読み取れません。下の「読み取れないとき」から URL とコードを入れてください。")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 入れた URL とコード（URL に #pair= が付いていれば、コードの欄は空でよい）
    private var manualLink: MobilePairLink? {
        let u = manualURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let link = MobilePairLink(string: u), manualCode.isEmpty { return link }
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let base = MobilePairLink.baseURL(from: u), code.count >= 6, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return MobilePairLink(baseURL: base, code: code)
    }

    private func checkCamera() async {
        guard DataScannerViewController.isSupported else { camera = .unsupported; return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            camera = DataScannerViewController.isAvailable ? .ready : .unsupported
        case .notDetermined:
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            camera = ok ? (DataScannerViewController.isAvailable ? .ready : .unsupported) : .denied
        default:
            camera = .denied
        }
    }

    private func found(_ text: String) {
        guard !working else { return }
        guard let link = MobilePairLink(string: text) else {
            notOurs = true
            return
        }
        notOurs = false
        connect(link)
    }

    private func connect(_ link: MobilePairLink?) {
        guard let link, !working, asking == nil else { return }
        // どの PC か分からない接続先・QR があれば、置き換えるか聞く（AppModel.qrReplaceCandidates）
        let list = model.qrReplaceCandidates(for: link, replacing: replacing)
        if !list.isEmpty {
            candidates = list
            asking = link
            return
        }
        start(link, replacing: replacing)
    }

    private func start(_ link: MobilePairLink, replacing replaceId: String?) {
        working = true
        failure = nil
        Task {
            let error = await model.connectByQR(link, replacing: replaceId)
            working = false
            if let error {
                failure = error
            } else {
                dismiss()
            }
        }
    }
}

/// VisionKit のカメラで QR コードだけを読む
struct QRScanner: UIViewControllerRepresentable {
    /// つないでいる間は読み取りを止める（同じ QR を何度も読まない）
    var paused: Bool
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
        if paused {
            if vc.isScanning { vc.stopScanning() }
        } else if !vc.isScanning {
            try? vc.startScanning()
        }
    }

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
        /// 同じ QR を続けて何度も渡さない
        private var last = ""

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let b) = item, let text = b.payloadStringValue, text != last {
                    last = text
                    onCode(text)
                    return
                }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            if case .barcode(let b) = item, let text = b.payloadStringValue {
                last = text
                onCode(text)
            }
        }
    }
}
