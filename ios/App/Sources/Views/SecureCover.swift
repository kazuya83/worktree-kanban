import SwiftUI
import UIKit

/// ロック中・アプリ切り替え画面で、画面の全部を覆う。
/// SwiftUI の overlay はシート・確認画面の下になる（シートを開いたまま戻ると、ロックの前に見えて押せる）ので、
/// 同じシーンのいちばん上に別の UIWindow を置いて、シートも含めて覆う
@MainActor
final class SecureCoverWindow {
    enum Mode: Equatable { case lock, privacy }

    private var window: UIWindow?
    private var mode: Mode?

    /// mode が nil なら覆いを外す
    func update(_ next: Mode?, model: AppModel) {
        guard next != mode || (next != nil && window == nil) else { return }
        mode = next
        guard let next else {
            window?.isHidden = true
            window = nil
            return
        }
        guard let scene = Self.scene() else { return }
        let w = window ?? UIWindow(windowScene: scene)
        // システムの確認画面（Face ID）より下、アプリのシート・アラートより上
        w.windowLevel = .alert + 1
        let content: AnyView = switch next {
        case .lock: AnyView(LockView().environment(model))
        case .privacy: AnyView(PrivacyCover())
        }
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .systemBackground
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    /// 覆いを出しているか（テスト用）
    var isShowing: Bool { window != nil && window?.isHidden == false }

    private static func scene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }
}
