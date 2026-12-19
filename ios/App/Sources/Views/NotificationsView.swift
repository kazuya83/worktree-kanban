import SwiftUI
import KanbanCore

/// 通知: 今のリポジトリの通知。開く・既読・消す
struct NotificationsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            Group {
                if let list = model.board?.notifications, !list.isEmpty {
                    List {
                        ForEach(list.sorted { $0.t > $1.t }) { n in
                            Button {
                                model.openFromNotification(n)
                            } label: {
                                NotificationRow(n: n)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    Task { await model.run("n:\(n.id)") { try await $0.clearNotifications(ids: [n.id]) } }
                                } label: {
                                    Label("消す", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                if !n.read {
                                    Button {
                                        Task { await model.run("n:\(n.id)") { try await $0.markNotificationsRead(ids: [n.id]) } }
                                    } label: {
                                        Label("既読", systemImage: "envelope.open")
                                    }
                                    .tint(.blue)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                } else {
                    ContentUnavailableView("通知はありません", systemImage: "bell.slash", description: Text("今のリポジトリの通知がここに出ます。"))
                }
            }
            .navigationTitle("通知")
            .connectionBanner()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            Task { await model.run("n:all") { try await $0.markNotificationsRead() } }
                        } label: {
                            Label("全部を既読にする", systemImage: "envelope.open")
                        }
                        Button(role: .destructive) {
                            confirmClear = true
                        } label: {
                            Label("全部を消す", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel(Text("通知の操作"))
                    }
                    .disabled(!model.canOperate || (model.board?.notifications.isEmpty ?? true))
                }
            }
            .confirmationDialog("通知を全部消しますか？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("全部を消す", role: .destructive) {
                    Task { await model.run("n:all") { try await $0.clearNotifications() } }
                }
                Button("キャンセル", role: .cancel) {}
            }
        }
    }
}

struct NotificationRow: View {
    let n: BoardNotification

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(n.read ? Color.clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: n.title).font(.subheadline.weight(n.read ? .regular : .semibold))
                if !n.cardTitle.isEmpty {
                    Text(verbatim: n.cardTitle).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                if !n.body.isEmpty {
                    Text(verbatim: n.body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if n.t > 0 {
                Text(Date(timeIntervalSince1970: n.t / 1000), format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }
}
