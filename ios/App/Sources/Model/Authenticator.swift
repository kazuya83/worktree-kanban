import Foundation
import LocalAuthentication

/// 本人の確認（Face ID・Touch ID。使えなければ端末のパスコード）。
/// マージ・PR の作成・「常に許可」の前と、起動時・前面に戻ったときに使う。
protocol Authenticating: Sendable {
    /// 確かめられたら true。reason はシステムの確認画面に出す文
    func authenticate(reason: String) async -> Bool
}

struct DeviceAuthenticator: Authenticating {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        // パスコードも設定していない端末では確かめようがないので、確認画面だけで通す
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return error?.code == LAError.passcodeNotSet.rawValue
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}

/// テスト・スクリーンショット用（いつも通す）
struct AlwaysAuthenticator: Authenticating {
    func authenticate(reason: String) async -> Bool { true }
}
