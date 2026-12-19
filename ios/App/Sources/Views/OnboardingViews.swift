import SwiftUI
import KanbanCore

/// 初めて開いたとき（接続先がなく、デモでもない）の画面。PC につなぐか、デモで試すかを選ぶ
struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "rectangle.split.3x1")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                    Text("Worktree Kanban")
                        .font(.largeTitle.bold())
                    Text("PC の Worktree Kanban のボードを iPhone で見て、エージェントの承認・質問・計画に答えます。")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Label("QR コードでつなぐ（かんたん）", systemImage: "qrcode.viewfinder").font(.headline)
                    Text("PC の「スマホから使う」に出る QR コードを読み取るだけでつながります。Cloudflare Tunnel を通るので、外出先でも使えます。マージ・PR の作成・完了は PC で行います。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button {
                        model.showScanQR = true
                    } label: {
                        Text("QR コードを読み取る").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("scanQR")
                }
                Divider()
                Label("SSH でつなぐ（全部の操作）", systemImage: "terminal").font(.headline)
                VStack(alignment: .leading, spacing: 16) {
                    step("1", "key", "この iPhone で鍵を作り、公開鍵（.pub）を PC に送って登録します")
                    step("2", "desktopcomputer", "PC で「RC設定」→「ホストを開始」を押し、出てきた6桁のコードを入れます")
                    step("3", "checkmark.shield", "ホストの鍵の指紋を確かめてつなぎます。次からは開くだけでつながります")
                }
                VStack(spacing: 12) {
                    Button {
                        model.showAddProfile = true
                    } label: {
                        Text("SSH でつなぐ").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("startPairing")
                    Button {
                        model.setDemoMode(true)
                    } label: {
                        Text("デモで試す（PC なし）").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("startDemo")
                }
                Text("このアプリは、あなたのホストの PC とだけ通信します。開発者のサーバーにデータは送りません。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }

    private func step(_ number: String, _ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: number).font(.caption.bold()).foregroundStyle(.secondary)
                Text(text).font(.callout)
            }
        }
    }
}

/// 初めてのホストの鍵の指紋を見せて、つないでよいかを聞く（ペアリングのシートに付ける）
struct HostKeyConfirmation: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let prompt = model.hostKeys
        content.alert(
            Text("ホストの鍵を確かめてください"),
            isPresented: Binding(get: { prompt.question != nil }, set: { if !$0, prompt.question != nil { prompt.answer(false) } }),
            presenting: prompt.question
        ) { _ in
            Button("同じなのでつなぐ") { prompt.answer(true) }
                .accessibilityIdentifier("trustHostKey")
            Button("つながない", role: .cancel) { prompt.answer(false) }
        } message: { q in
            Text("「\(q.hostLabel)」に初めてつなぎます。PC で次のコマンドを実行し、出てきた指紋が同じときだけつないでください。")
                + Text(verbatim: "\n\n\(q.fingerprint)\n\n\(Self.commands(for: q.algorithm))")
        }
    }

    /// PC でホストの鍵の指紋を出すコマンド（Mac・Linux と Windows）
    static func commands(for algorithm: String) -> String {
        let file: String
        switch algorithm {
        case "ssh-ed25519": file = "ssh_host_ed25519_key.pub"
        case "ssh-rsa", "rsa-sha2-256", "rsa-sha2-512": file = "ssh_host_rsa_key.pub"
        default: file = "ssh_host_ecdsa_key.pub"
        }
        return "Mac / Linux:\nssh-keygen -lf /etc/ssh/\(file)\nWindows:\nssh-keygen -lf C:\\ProgramData\\ssh\\\(file)"
    }
}

extension View {
    func hostKeyConfirmation() -> some View { modifier(HostKeyConfirmation()) }
}

/// プライバシーポリシー（アプリ内に置く）
struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section {
                Text("Worktree Kanban for iOS は、あなたが登録したホストの PC とだけ、SSH で暗号化して通信します。開発者や第三者のサーバーには、どんなデータも送りません。広告・解析・トラッキングの仕組みは入っていません。")
            }
            Section("この端末に残すもの") {
                Text("SSH の鍵（Secure Enclave の中。外には出せません）、ペアリングのトークンとホストの鍵（Keychain。この端末だけ・iCloud に同期しません）、接続先の一覧と設定、最後に受け取ったボード（暗号化し、バックアップから外します）。")
            }
            Section("残さないもの") {
                Text("タスクの会話と差分は表示するときに読むだけで、保存しません。ログにトークン・コード・会話の内容は書きません。")
            }
            Section("消すには") {
                Text("設定で接続先を削除すると、そのトークン・ホストの鍵・保存したボードを消します。アプリを削除すると、この端末のデータはすべて消えます。")
            }
            Section("問い合わせ") {
                Text(verbatim: "https://github.com/kazuya83/worktree-kanban/issues")
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("プライバシーポリシー")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// iPhone をなくしたときの手順
struct LostPhoneView: View {
    var body: some View {
        List {
            Section {
                Text("なくした iPhone から PC を操作されないように、PC 側で次の2つを行います。iPhone の鍵は Secure Enclave の中にあり、ほかの端末には写せないので、この2つで止められます。")
            }
            Section("1. 公開鍵の行を消す") {
                Text("PC の authorized_keys から、末尾が「worktree-kanban-iphone」の行を消します。")
                Text(verbatim: "Mac / Linux: ~/.ssh/authorized_keys\nWindows: C:\\Users\\<user>\\.ssh\\authorized_keys\n(Administrators: C:\\ProgramData\\ssh\\administrators_authorized_keys)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            Section("2. ペアを破棄する") {
                Text("PC の Worktree Kanban で「RC設定」を開き、「ペアを破棄」を押します。この iPhone のトークンが無効になります。")
            }
            Section("見つかったら") {
                Text("設定で鍵を作り直し、公開鍵を PC に登録し直してから、6桁のコードでペアリングし直します。")
            }
        }
        .navigationTitle("iPhone をなくしたとき")
        .navigationBarTitleDisplayMode(.inline)
    }
}
