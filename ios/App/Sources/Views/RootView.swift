import SwiftUI
import KanbanCore

/// 4つのタブ（あなた待ち・ボード・通知・設定）。起動したら最初に「あなた待ち」を出す
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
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
        // アプリ切り替え画面・ロック中は、ボードを隠す
        .overlay {
            if model.locked {
                LockView()
            } else if scenePhase != .active {
                PrivacyCover()
            }
        }
        .alert("操作できませんでした", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: model.alertMessage ?? "")
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.scenePhaseChanged(phase)
        }
        .task(id: model.board?.cards.count) {
            // スクリーンショット用: 指定のタスクを開く
            if let id = model.launch.openCard, model.boardPath.isEmpty, model.card(id) != nil {
                model.selectedTab = .board
                model.boardPath = [id]
            }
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
            bar(icon: "key", tint: .orange) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ペアリングが必要です。設定から6桁のコードを入れてください")
                    if !message.isEmpty { Text(verbatim: message).font(.caption2).foregroundStyle(.secondary) }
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
                    if let t = model.lastUpdatedText {
                        Text("最終更新 \(t)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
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
