import SwiftUI

/// エージェントの表示名とアイコン（PC 版の renderer/renderer.js の AGENTS・renderer/icons.js の AGENT_ICON にそろえる）
enum AgentInfo {
    /// エージェント ID → 短い表示名
    static let shortNames: [String: String] = [
        "claude": "Claude", "codex": "Codex", "antigravity": "Antigravity", "gemini": "Gemini",
        "cursor": "Cursor", "opencode": "OpenCode", "copilot": "Copilot", "amp": "Amp", "pi": "Pi", "droid": "Droid",
    ]

    /// 短い表示名（知らない ID はそのまま）
    static func shortName(_ agent: String) -> String {
        shortNames[agent] ?? agent
    }

    /// 画像アセットの名前（ios/scripts/make-agent-icons.js で書き出したもの）。知らない ID は汎用の bot
    static func iconAsset(_ agent: String) -> String {
        "AgentIcons/" + (shortNames[agent] == nil ? "bot" : agent)
    }
}

/// 会話の頭に出すエージェントのアイコン（PC 版の .c-avatar と同じく、アクセント色の角丸の中に白で描く）
struct AgentAvatar: View {
    let agent: String
    var size: CGFloat = 26

    var body: some View {
        Image(AgentInfo.iconAsset(agent))
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size * 0.62, height: size * 0.62)
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
            .accessibilityLabel(Text(verbatim: AgentInfo.shortName(agent)))
    }
}
