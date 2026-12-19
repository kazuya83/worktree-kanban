import Foundation
import LocalAuthentication

/// 本人の確認（Face ID・Touch ID。使えなければ端末のパスコード）。
/// マージ・PR の作成・「常に許可」の前と、起動時・前面に戻ったときに使う。
protocol Authenticating: Sendable {
    /// 確かめられたら true。reason はシステムの確認画面に出す文。
    /// 確かめようがない（パスコードも設定していない）ときは false（操作を通さない）
    func authenticate(reason: String) async -> Bool
    /// 確かめようがないときの理由（画面に出す）。確かめられるなら nil
    func unavailableReason() -> String?
}

extension Authenticating {
    func unavailableReason() -> String? { nil }
}

struct DeviceAuthenticator: Authenticating {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        // Face ID もパスコードも使えない端末では、本人かを確かめられないので通さない
        // （このアプリからホストの PC を操作できるため。パスコードを設定してもらう）
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return false
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }

    func unavailableReason() -> String? {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return nil }
        if error?.code == LAError.passcodeNotSet.rawValue {
            return String(localized: "この iPhone にパスコードが設定されていないため、本人かを確かめられません。設定アプリでパスコードを設定してください。")
        }
        return String(localized: "この iPhone では本人の確認（Face ID・パスコード）を使えません。")
    }
}

/// テスト・スクリーンショット用（いつも通す）
struct AlwaysAuthenticator: Authenticating {
    func authenticate(reason: String) async -> Bool { true }
}

