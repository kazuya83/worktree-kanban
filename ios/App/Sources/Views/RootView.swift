import SwiftUI
import KanbanCore

/// 4つのタブ（あなた待ち・ボード・通知・設定）。起動したら最初に「あなた待ち」を出す
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var cover = SecureCoverWindow()

    private var coverMode: SecureCoverWindow.Mode? {
        if model.locked { return .lock }
        if scenePhase != .active { return .privacy }
        return nil
    }

    var body: some View {
        @Bindable var model = model
        Group {
            if model.needsOnboarding {
                WelcomeView()
            } else {
                tabs
            }
        }
        // 初めての接続の流れと、コードの入れ直し（BAD_TOKEN のとき）は、どの画面からでも出す
        .sheet(isPresented: $model.showAddProfile) { AddProfileView().sheetOperationAlert() }
        .sheet(isPresented: $model.showPairing) { PairingView().sheetOperationAlert() }
        .sheet(isPresented: $model.showScanQR) { ScanQRView().sheetOperationAlert() }
        // アプリ切り替え画面・ロック中は、シート・確認画面も含めて全部を隠す（いちばん上の別のウィンドウで覆う）
        .onChange(of: coverMode, initial: true) { _, mode in
            cover.update(mode, model: model)
        }
        // 失敗の知らせ。シートを出している間は、いちばん上のシートが出す（operationAlert）
        .operationAlert(depth: 0)
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.scenePhaseChanged(phase)
        }
        .task {
            // スクリーンショット用: 初めての接続のシートを開く
            if model.launch.sheet == "addProfile" { model.showAddProfile = true }
        }
        .task(id: model.board?.cards.count) {
            // スクリーンショット用: 指定のタスクを開く
            if let id = model.launch.openCard, model.boardPath.isEmpty, model.card(id) != nil {
                model.selectedTab = .board
                model.boardPath = [id]
            }
        }
    }

    private var tabs: some View {
        @Bindable var model = model
        return TabView(selection: $model.selectedTab) {
            InboxView()
                .tabItem { Label("あなた待ち", systemImage: "tray.full") }
                .badge(model.inboxEntries.count)
                .tag(AppModel.Tab.inbox)
            BoardView()
                .tabItem { Label("ボード", systemImage: "rectangle.split.3x1") }
                .tag(AppModel.Tab.board)
            NotificationsView()
                .tabItem { Label("通知", systemImage: "bell") }
                .badge(model.board?.unreadNotificationCount ?? 0)
                .tag(AppModel.Tab.notifications)
            SettingsView()
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(AppModel.Tab.settings)
        }
    }
}

/// アプリ切り替え画面で出す覆い（ボードの中身を見せない）
struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.background)
            VStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("Worktree Kanban")
                    .font(.headline)
            }
        }
        .ignoresSafeArea()
    }
}

/// 起動時・前面に戻ったときの Face ID
struct LockView: View {
    @Environment(AppModel.self) private var model
    @State private var tried = false

    var body: some View {
        ZStack {
            Rectangle().fill(.background)
            VStack(spacing: 20) {
                Image(systemName: "faceid")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                Text("ロックしています")
                    .font(.title3.bold())
                Text("このアプリからホストの PC を操作できるため、本人かを確かめてから開きます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                if let why = model.authUnavailableReason {
                    // パスコードを設定していない端末では開けない（確かめずに通すことはしない）
                    Label {
                        Text(verbatim: why)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 32)
                }
                Button {
                    Task { await model.unlock() }
                } label: {
                    Text("ロックを解除")
                        .frame(maxWidth: 240)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .ignoresSafeArea()
        .task {
            guard !tried else { return }
            tried = true
            await model.unlock()
        }
    }
}

/// 接続の様子の帯。切れている間は「最終更新 12:34」を出す
struct ConnectionBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.connection {
        case .connected:
            EmptyView()
        case .needsPairing(let message):
            Button {
                model.showPairing = true
            } label: {
                bar(icon: "key", tint: .orange) {
                    VStack(alignment: .leading, spacing: 2) {
                        if model.profile?.isTunnel == true {
                            Text("ペアリングが必要です。ここを押して、PC の「スマホから使う」の QR コードを読み取ってください")
                        } else {
                            Text("ペアリングが必要です。ここを押して6桁のコードを入れてください")
                        }
                        if !message.isEmpty { Text(verbatim: message).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            .buttonStyle(.plain)
        case .stopped(let message):
            // 人の手が要る失敗（公開鍵が未登録・ホストの鍵が違うなど）。理由を出して、直したら押してもらう
            bar(icon: "exclamationmark.triangle", tint: .red) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("つなげませんでした")
                    Text(verbatim: message).font(.caption2).foregroundStyle(.secondary)
                    if let t = model.lastUpdatedText {
                        Text("最終更新 \(t)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Button("もう一度つなぐ") { model.retryConnection() }
                        .font(.caption.bold())
                        .accessibilityIdentifier("retryConnection")
                }
            }
        case .idle where model.profile == nil:
            bar(icon: "desktopcomputer", tint: .secondary) {
                Text("接続先がありません。設定で追加するか、デモモードで試してください")
            }
        default:
            bar(icon: "wifi.slash", tint: .orange) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stateText)
                    if let e = model.snapshot?.lastError, !isSuspended {
                        Text(verbatim: e).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                    }
                    if let t = model.lastUpdatedText {
                        Text("最終更新 \(t)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var isSuspended: Bool {
        if case .suspended = model.connection { return true }
        return false
    }

    private var stateText: LocalizedStringKey {
        switch model.connection {
        case .connecting: return "つないでいます…"
        case .waitingToRetry(_, let s): return "つながっていません。\(String(s)) 秒後にもう一度試します"
        case .suspended: return "接続を閉じています"
        default: return "つながっていません"
        }
    }

    private func bar<C: View>(icon: String, tint: Color, @ViewBuilder content: () -> C) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            content().font(.footnote)
            Spacer(minLength: 0)
            if case .connecting = model.connection { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connectionBanner")
    }
}

extension View {
    /// 画面の上に接続の帯を付ける
    func connectionBanner() -> some View {
        safeAreaInset(edge: .top, spacing: 0) { ConnectionBanner() }
    }
}

/// 操作の失敗（理由・結果が分からないときの知らせ）を出すアラート。
/// シートを出している間は下の画面のアラートが出ないので、いちばん上の画面（depth が sheetDepth と同じもの）だけが出す
struct OperationAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    let depth: Int

    func body(content: Content) -> some View {
        content.alert("操作できませんでした", isPresented: Binding(
            get: { model.alertMessage != nil && model.sheetDepth == depth },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: model.alertMessage ?? "")
        }
    }
}

/// シートの中身に付ける。シートの深さを数え、そのシートの中で失敗の知らせを出す
struct SheetOperationAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var depth: Int?

    func body(content: Content) -> some View {
        content
            .modifier(OperationAlert(depth: depth ?? -1))
            .onAppear { if depth == nil { depth = model.sheetAppeared() } }
            .onDisappear {
                if depth != nil {
                    model.sheetDisappeared()
                    depth = nil
                }
            }
    }
}

extension View {
    func operationAlert(depth: Int) -> some View { modifier(OperationAlert(depth: depth)) }
    /// シートの中身に付ける（マージ・PR・タスクの作成など。失敗をシートの中で知らせる）
    func sheetOperationAlert() -> some View { modifier(SheetOperationAlert()) }
}
