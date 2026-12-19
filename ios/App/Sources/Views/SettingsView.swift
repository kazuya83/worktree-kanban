import SwiftUI
import KanbanCore

/// 設定: 接続先の一覧・鍵・Face ID・デモモード
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false
    @State private var pairing = false
    @State private var deleting: ConnectionProfile?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { model.prefs.demoMode }, set: { model.setDemoMode($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("デモモード")
                            Text("PC なしで、作り物のボードを触れます").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("demoMode")
                }

                Section {
                    ForEach(model.prefs.profiles) { p in
                        Button {
                            model.selectProfile(p.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: p.displayName).foregroundStyle(.primary)
                                    Text(verbatim: p.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !model.prefs.demoMode && model.profile?.id == p.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { deleting = p } label: { Label("削除", systemImage: "trash") }
                        }
                    }
                    Button {
                        adding = true
                    } label: {
                        Label("接続先を追加", systemImage: "plus")
                    }
                    if case .needsPairing = model.connection, model.profile?.isDemo == false {
                        Button {
                            pairing = true
                        } label: {
                            Label("6桁のコードでペアリング", systemImage: "number")
                        }
                    }
                } header: {
                    Text("接続先")
                } footer: {
                    Text("ホストの PC の Worktree Kanban で「RC設定」→「ホストを開始」を押してからつなぎます。外出先では Tailscale の IP か名前を使います。")
                }

                KeySection()

                Section {
                    Toggle("起動時に Face ID", isOn: Binding(get: { model.prefs.lockOnLaunch }, set: { on in Task { await model.setLockOnLaunch(on) } }))
                } header: {
                    Text("セキュリティ")
                } footer: {
                    Text("マージ・PR の作成・「常に許可」は、この設定にかかわらず、毎回 Face ID で確かめます。")
                }

                Section("iPhone をなくしたとき") {
                    Text("PC の ~/.ssh/authorized_keys から、この iPhone の鍵の行を消し、PC の「RC設定」でペアを破棄してください。")
                        .font(.footnote)
                }

                Section {
                    Text("このアプリは、あなたのホストの PC とだけ通信します。開発者のサーバーにデータは送りません。会話と差分は保存せず、最後のボードだけをこの端末に暗号化して残します。")
                        .font(.footnote)
                    LabeledContent("バージョン") { Text(verbatim: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") }
                } header: {
                    Text("このアプリについて")
                }
            }
            .navigationTitle("設定")
            .sheet(isPresented: $adding) { AddProfileView() }
            .sheet(isPresented: $pairing) { PairingView() }
            .confirmationDialog(Text("「\(deleting?.displayName ?? "")」を削除しますか？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { p in
                Button("削除", role: .destructive) { Task { await model.deleteProfile(p) } }
                Button("キャンセル", role: .cancel) {}
            } message: { _ in
                Text("この接続先のトークンと、保存した最後のボードを消します。")
            }
        }
    }
}

/// この端末の鍵（Secure Enclave の P-256）。公開鍵の .pub を共有シートで PC に送る
struct KeySection: View {
    @Environment(AppModel.self) private var model
    @State private var key: String?
    @State private var loaded = false
    @State private var creating = false

    var body: some View {
        Section {
            if let key {
                Text(verbatim: key)
                    .font(.caption2.monospaced())
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                ShareLink(item: PublicKeyFile(text: key), preview: SharePreview("worktree-kanban-ios.pub")) {
                    Label("公開鍵（.pub）を共有", systemImage: "square.and.arrow.up")
                }
            } else if loaded {
                Button {
                    creating = true
                    Task {
                        do { key = try await model.createKey() } catch { model.alertMessage = error.localizedDescription }
                        creating = false
                    }
                } label: {
                    Label("鍵を作る", systemImage: "key")
                }
                .disabled(creating)
            } else {
                ProgressView()
            }
        } header: {
            Text("この iPhone の鍵")
        } footer: {
            Text("鍵は Secure Enclave の中で作り、外には出しません。公開鍵を PC の「RC設定」→「操作側の公開鍵を登録する」で登録してください。")
        }
        .task {
            key = await model.publicKey()
            loaded = true
        }
    }
}

/// 共有シートに出す公開鍵のファイル
struct PublicKeyFile: Transferable {
    let text: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("worktree-kanban-ios.pub")
            try (file.text + "\n").write(to: url, atomically: true, encoding: .utf8)
            return SentTransferredFile(url)
        }
    }
}

/// 接続先を追加する（そのあと6桁のコードでペアリングする）
struct AddProfileView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var code = ""
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名前（任意）", text: $name)
                    TextField("接続先（Tailscale の IP か名前）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("ポート", text: $port)
                        .keyboardType(.numberPad)
                    TextField("ユーザー名", text: $user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("ホストの PC")
                }
                Section {
                    TextField("6桁のコード", text: $code)
                        .keyboardType(.numberPad)
                        .font(.title3.monospacedDigit())
                } header: {
                    Text("ペアリング")
                } footer: {
                    Text("PC で「ホストを開始」を押すと出るコードです（10分で切れます）。つなぐ前に、ホストの鍵の指紋を確かめる画面が出ます。")
                }
            }
            .navigationTitle("接続先を追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("つなぐ") { add() }
                        .disabled(working || host.trimmingCharacters(in: .whitespaces).isEmpty || user.trimmingCharacters(in: .whitespaces).isEmpty || !isCode(code))
                }
            }
        }
    }

    private func add() {
        let p = ConnectionProfile(name: name.trimmingCharacters(in: .whitespaces), host: host.trimmingCharacters(in: .whitespaces), port: Int(port) ?? 22, user: user.trimmingCharacters(in: .whitespaces))
        model.addProfile(p)
        working = true
        let c = code
        Task {
            let ok = await model.pair(code: c)
            working = false
            if ok { dismiss() }
        }
    }
}

/// トークンが無効になったときの、6桁のコードの入れ直し
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("6桁のコード", text: $code)
                        .keyboardType(.numberPad)
                        .font(.title3.monospacedDigit())
                } footer: {
                    Text("PC で「ホストを開始」を押すと出るコードです（10分で切れます）。")
                }
            }
            .navigationTitle("ペアリング")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("つなぐ") {
                        working = true
                        Task {
                            let ok = await model.pair(code: code)
                            working = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(working || !isCode(code))
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private func isCode(_ s: String) -> Bool { s.count == 6 && s.allSatisfy(\.isASCII) && s.allSatisfy(\.isNumber) }
