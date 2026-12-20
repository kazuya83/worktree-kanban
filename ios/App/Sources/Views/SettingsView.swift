import SwiftUI
import KanbanCore

/// 設定: 接続先の一覧・鍵・Face ID・デモモード
struct SettingsView: View {
    @Environment(AppModel.self) private var model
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
                        model.showScanQR = true
                    } label: {
                        Label("QR コードを読み取って追加", systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("addByQR")
                    Button {
                        model.showAddProfile = true
                    } label: {
                        Label("SSH の接続先を追加", systemImage: "plus")
                    }
                    if case .needsPairing = model.connection, model.profile?.isDemo == false {
                        Button {
                            model.showPairing = true
                        } label: {
                            if model.profile?.isTunnel == true {
                                Label("QR コードでペアリングし直す", systemImage: "qrcode.viewfinder")
                            } else {
                                Label("6桁のコードでペアリング", systemImage: "number")
                            }
                        }
                    }
                } header: {
                    Text("接続先")
                } footer: {
                    Text("QR コード：PC の「スマホから使う」の QR コードを読み取ります（Cloudflare 経由。マージ・PR・完了は使えません）。SSH：PC の「RC設定」→「ホストを開始」を押してからつなぎます。外出先では Tailscale の IP か名前を使います。")
                }

                KeySection()

                Section {
                    Toggle("起動時に Face ID", isOn: Binding(get: { model.prefs.lockOnLaunch }, set: { on in Task { await model.setLockOnLaunch(on) } }))
                } header: {
                    Text("セキュリティ")
                } footer: {
                    Text("マージ・PR の作成・「常に許可」は、この設定にかかわらず、毎回 Face ID で確かめます。")
                }

                Section {
                    NavigationLink {
                        LostPhoneView()
                    } label: {
                        Label("iPhone をなくしたとき", systemImage: "exclamationmark.lock")
                    }
                    .accessibilityIdentifier("lostPhone")
                } footer: {
                    Text("PC の ~/.ssh/authorized_keys から、この iPhone の鍵の行を消し、PC の「RC設定」でペアを破棄してください。")
                }

                Section {
                    Text("このアプリは、あなたのホストの PC とだけ通信します。開発者のサーバーにデータは送りません。会話と差分は保存せず、最後のボードだけをこの端末に暗号化して残します。")
                        .font(.footnote)
                    NavigationLink {
                        PrivacyPolicyView()
                    } label: {
                        Label("プライバシーポリシー", systemImage: "hand.raised")
                    }
                    .accessibilityIdentifier("privacyPolicy")
                    LabeledContent("バージョン") { Text(verbatim: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") }
                } header: {
                    Text("このアプリについて")
                }
            }
            .navigationTitle("設定")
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
    /// 初めての接続の流れでは「1. この iPhone の鍵」と出す
    var step = false
    @Environment(AppModel.self) private var model
    @State private var key: String?
    @State private var loaded = false
    @State private var creating = false
    @State private var failure: String?

    var body: some View {
        Section {
            if let failure {
                Text(verbatim: failure).font(.footnote).foregroundStyle(.red)
            }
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
                        do {
                            key = try await model.createKey()
                            model.hasKey = true
                        } catch {
                            failure = error.localizedDescription
                        }
                        creating = false
                    }
                } label: {
                    Label("鍵を作る", systemImage: "key")
                }
                .disabled(creating)
                .accessibilityIdentifier("createKey")
            } else {
                ProgressView()
            }
        } header: {
            if step { Text("1. この iPhone の鍵") } else { Text("この iPhone の鍵") }
        } footer: {
            Text("鍵は Secure Enclave の中で作り、外には出しません。公開鍵を PC の「RC設定」→「操作側の公開鍵を登録する」で登録してください。")
        }
        .task {
            key = await model.publicKey()
            model.hasKey = key != nil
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

/// 初めての接続の流れ: 1. 鍵を作り .pub を共有する → 2. 接続先・ユーザー名 → 3. 6桁のコード →（ホストの鍵の指紋を確かめて）つなぐ
struct AddProfileView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var profileId = UUID().uuidString
    @State private var added = false
    /// 画面を開いたときに選んでいた接続先（つながらないまま閉じたら、これに戻す）
    @State private var previousCurrent: String?
    @State private var rememberedPrevious = false
    /// つながって閉じた（閉じたときに後始末をしない）
    @State private var connected = false
    @State private var name = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                KeySection(step: true)
                Section {
                    TextField("名前（任意）", text: $name)
                    TextField("接続先（Tailscale の IP か名前）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("host")
                    TextField("ポート", text: $port)
                        .keyboardType(.numberPad)
                    TextField("ユーザー名", text: $user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("user")
                } header: {
                    Text("2. ホストの PC")
                } footer: {
                    Text("ユーザー名は、PC にログインするときの名前です。外出先からは Tailscale の IP（100.x.y.z）か名前を使います。")
                }
                Section {
                    TextField("6桁のコード", text: $code)
                        .keyboardType(.numberPad)
                        .font(.title3.monospacedDigit())
                        .accessibilityIdentifier("pairingCode")
                } header: {
                    Text("3. ペアリング")
                } footer: {
                    Text("PC で「ホストを開始」を押すと出るコードです（10分で切れます）。つなぐ前に、ホストの鍵の指紋を確かめる画面が出ます。")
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
                            .accessibilityIdentifier("pairingError")
                    } header: {
                        Text("つなげませんでした")
                    }
                }
            }
            .navigationTitle("接続先を追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { cancel() }.disabled(working) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("つなぐ") { connect() }
                        .disabled(!canConnect)
                        .accessibilityIdentifier("connect")
                }
            }
            .hostKeyConfirmation()
        }
        .interactiveDismissDisabled(working)
        // 下へスワイプして閉じたときは cancel() を通らないので、閉じたときに後始末をする
        .onDisappear { cleanUpIfNotConnected() }
    }

    private var canConnect: Bool {
        !working && model.hasKey && !trimmed(host).isEmpty && !trimmed(user).isEmpty && isCode(code) && (Int(port).map { (1...65535).contains($0) } ?? false)
    }

    private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func connect() {
        let p = ConnectionProfile(id: profileId, name: trimmed(name), host: trimmed(host), port: Int(port) ?? 22, user: trimmed(user))
        if !rememberedPrevious {
            previousCurrent = model.prefs.currentProfileId
            rememberedPrevious = true
        }
        let newName = p.name
        working = true
        failure = nil
        let c = code
        Task {
            // 入れ直してもう一度押したとき・同じ user@host:port の接続先がもうあるときは、それを置き換える（増やさない）。
            // 前からある接続先は、アドレスを直して押し直しても上書きしない
            let used = await model.addSSHProfile(p, owned: added ? profileId : nil)
            profileId = used.id
            // 前からあった接続先は、つながらないまま閉じても消さない
            added = !used.existed
            let error = await model.pair(code: c)
            working = false
            if let error {
                failure = error
            } else {
                // 前からある接続先の名前は、つながってから替える（失敗してキャンセルしたら前のまま）
                if used.existed { model.applySSHName(newName, to: used.id) }
                connected = true
                dismiss()
            }
        }
    }

    /// 「キャンセル」。後始末は、閉じたとき（onDisappear）に下へスワイプして閉じたときと同じく行う
    private func cancel() {
        dismiss()
    }

    /// つながらないまま閉じたら（キャンセル・下へスワイプ）、足した接続先を消し、選んでいた接続先に戻す（中途半端な接続先を残さない）
    private func cleanUpIfNotConnected() {
        guard !connected, rememberedPrevious else { return }
        let (id, mine, prev) = (profileId, added, previousCurrent)
        Task { await model.cancelSSHProfile(id: id, added: mine, previousCurrent: prev) }
    }
}

/// トークンが無効になったときの、6桁のコードの入れ直し
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?
    @State private var scanning = false

    /// QR コード（Cloudflare 経由）でつないだ接続先か
    private var tunnel: Bool { model.profile?.isTunnel == true }

    var body: some View {
        NavigationStack {
            Form {
                if tunnel {
                    Section {
                        Button {
                            scanning = true
                        } label: {
                            Label("QR コードを読み取る", systemImage: "qrcode.viewfinder")
                        }
                    } footer: {
                        Text("PC の「スマホから使う」で新しいコードを出して、QR コードを読み取ります。PC のアプリを起動し直して URL が変わったときも、読み取れば新しい URL に替わります。")
                    }
                }
                Section {
                    if tunnel {
                        TextField("コード（8文字）", text: $code)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.title3.monospaced())
                    } else {
                        TextField("6桁のコード", text: $code)
                            .keyboardType(.numberPad)
                            .font(.title3.monospacedDigit())
                    }
                } header: {
                    if let p = model.profile { Text(verbatim: p.address) }
                } footer: {
                    if tunnel {
                        Text("URL が変わっていなければ、QR コードの横に出ているコードを入れてもつながります（10分で切れます）。")
                    } else {
                        Text("PC で「ホストを開始」を押すと出るコードです（10分で切れます）。")
                    }
                }
                if let failure {
                    Section {
                        Text(verbatim: failure).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("ペアリング")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("つなぐ") {
                        working = true
                        failure = nil
                        Task {
                            let error = await model.pair(code: code)
                            working = false
                            if let error { failure = error } else { dismiss() }
                        }
                    }
                    .disabled(working || !(tunnel ? isTunnelCode(code) : isCode(code)))
                }
            }
            .hostKeyConfirmation()
            // 読み取ってつながると AppModel.pair が showPairing を下ろすので、この画面ごと閉じる
            .sheet(isPresented: $scanning) {
                ScanQRView(replacing: model.profile?.id).sheetOperationAlert()
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private func isCode(_ s: String) -> Bool { s.count == 6 && s.allSatisfy(\.isASCII) && s.allSatisfy(\.isNumber) }

/// 「スマホから使う」のコード（英数字 8 文字。区切りの空白・ハイフンはホストが外す）
private func isTunnelCode(_ s: String) -> Bool {
    let c = s.filter { $0.isLetter || $0.isNumber }
    return c.count >= 6 && c.count <= 12 && c.allSatisfy(\.isASCII)
}
