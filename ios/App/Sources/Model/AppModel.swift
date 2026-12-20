import Foundation
import Network
import Observation
import SwiftUI
import KanbanCore

/// 画面の状態。BoardStore（KanbanCore）から届くボードを持ち、操作は BoardStore → BoardTransport を通して送る。
/// 通信の方式（SSH・デモ）は ConnectionBackend が決め、ここでは知らない。
@MainActor
@Observable
final class AppModel {
    enum Tab: String, Hashable, CaseIterable {
        case inbox, board, notifications, settings
    }

    // MARK: 画面に出すもの

    /// BoardStore から最後に届いた状態（まだ届いていなければ nil）
    private(set) var snapshot: BoardSnapshot?
    private(set) var layout: BoardLayout?
    private(set) var rules: BoardRules?
    private(set) var prefs: AppPreferences
    private(set) var profile: ConnectionProfile?
    /// 起動時・前面に戻ったときの Face ID がまだ済んでいない（この間は、操作を送らない）
    var locked: Bool
    /// 本人の確認を使えない理由（パスコードを設定していないなど）。ロック画面に出す
    private(set) var authUnavailableReason: String?
    var selectedTab: Tab = .inbox
    var boardPath: [String] = []
    var inboxPath: [String] = []
    /// 操作に失敗したときに出す文
    var alertMessage: String?
    /// 開いているシートの重なり（0 ならシートなし）。失敗の知らせは、いちばん上の画面が出す
    /// （シートを出している間、下の画面のアラートは出ないため。View の operationAlert()）
    private(set) var sheetDepth = 0

    /// シートを出したときに呼ぶ。そのシートの深さを返す
    func sheetAppeared() -> Int {
        sheetDepth += 1
        return sheetDepth
    }

    func sheetDisappeared() {
        sheetDepth = max(0, sheetDepth - 1)
    }
    /// 送っている途中の操作（ボタンを押せなくする）
    private(set) var busy: Set<String> = []
    /// 接続先を追加する画面（初めての接続の流れ）を出す
    var showAddProfile = false
    /// 6桁のコードの入れ直しの画面を出す（トークンが無効になったとき）
    var showPairing = false
    /// QR コード（PC の「スマホから使う」）を読み取る画面を出す
    var showScanQR = false
    /// 6桁のコードでペアリングしている途中
    private(set) var pairing = false
    /// この iPhone の SSH の鍵を作ってあるか（初めての接続の流れで、鍵を作るまで「つなぐ」を押せなくする）
    var hasKey = false
    /// 初めてのホストの指紋を確かめる問い（ペアリングの間だけ出す）
    let hostKeys: HostKeyPrompt

    // MARK: 中で使うもの

    private let backend: any ConnectionBackend
    private let authenticator: any Authenticating
    private let prefsURL: URL?
    private var store: BoardStore?
    private var updatesTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var lastInterface: NWInterface.InterfaceType?
    /// 前面に戻ったときに、つなぎ直さない（スクリーンショット用に切れた状態を見せる）
    private let stayOffline: Bool
    /// 起動のときの指定（スクリーンショット用）
    let launch: LaunchOptions

    init(backend: any ConnectionBackend, authenticator: any Authenticating, prefsURL: URL? = AppPreferences.defaultURL, launch: LaunchOptions = LaunchOptions(), hostKeys: HostKeyPrompt? = nil) {
        self.backend = backend
        self.hostKeys = hostKeys ?? HostKeyPrompt()
        self.authenticator = authenticator
        self.prefsURL = prefsURL
        var p = prefsURL.map(AppPreferences.load(from:)) ?? AppPreferences()
        if launch.forceDemo { p.demoMode = true }
        prefs = p
        locked = p.lockOnLaunch && !launch.skipLock
        stayOffline = launch.offline
        self.launch = launch
        if let t = launch.tab { selectedTab = t }
        do {
            let r = try BoardRules.bundled()
            try r.setLanguage(CoreText.languageCode)
            rules = r
        } catch {
            alertMessage = error.localizedDescription
        }
        activateCurrentProfile()
    }

    // MARK: - 接続先

    /// デモモードならデモ、そうでなければ選んでいる接続先
    var activeProfile: ConnectionProfile? {
        if prefs.demoMode { return .demo }
        return prefs.profiles.first { $0.id == prefs.currentProfileId } ?? prefs.profiles.first
    }

    private func savePrefs() {
        if let prefsURL { prefs.save(to: prefsURL) }
    }

    private func activateCurrentProfile() {
        let next = activeProfile
        guard next != profile || store == nil else { return }
        let old = store
        updatesTask?.cancel()
        updatesTask = nil
        store = nil
        boardPath = []
        inboxPath = []
        layout = nil
        snapshot = nil
        profile = next
        if let old { Task { await old.suspend() } }
        galleryCache.removeAllObjects()
        guard let next else { return }
        let s = BoardStore(transport: backend.makeTransport(for: next), tokens: backend.tokenStore(for: next), cache: BoardCache.forProfile(next.id))
        store = s
        updatesTask = Task { [weak self] in
            for await snap in await s.updates() {
                guard let self else { return }
                self.apply(snap)
                if self.stayOffline, snap.connection.isConnected {
                    await s.suspend()
                }
            }
        }
        Task { await s.start() }
    }

    func setDemoMode(_ on: Bool) {
        prefs.demoMode = on
        savePrefs()
        activateCurrentProfile()
    }

    func setLockOnLaunch(_ on: Bool) async {
        // 切るときは本人かを確かめる（なくした iPhone で切られないように）
        if !on, !(await authenticator.authenticate(reason: String(localized: "起動時の Face ID を切ります"))) { return }
        prefs.lockOnLaunch = on
        savePrefs()
    }

    /// 接続先がまだ無く、デモでもない（初めて開いたとき）。はじめの画面を出す
    var needsOnboarding: Bool { prefs.profiles.isEmpty && !prefs.demoMode }

    /// 接続先を足す（同じ id があれば置き換える。ペアリングに失敗して入れ直したとき）
    func addProfile(_ p: ConnectionProfile) {
        if let i = prefs.profiles.firstIndex(where: { $0.id == p.id }) {
            prefs.profiles[i] = p
            if profile?.id == p.id { profile = nil }
        } else {
            prefs.profiles.append(p)
        }
        prefs.currentProfileId = p.id
        prefs.demoMode = false
        savePrefs()
        activateCurrentProfile()
    }

    func selectProfile(_ id: String) {
        prefs.currentProfileId = id
        prefs.demoMode = false
        savePrefs()
        activateCurrentProfile()
    }

    func deleteProfile(_ p: ConnectionProfile) async {
        if refuseWhileLocked() { return }
        if profile?.id == p.id, let s = store { await s.forget() }
        await backend.forget(p, remaining: prefs.profiles.filter { $0.id != p.id })
        BoardCache.forProfile(p.id).clear()
        prefs.profiles.removeAll { $0.id == p.id }
        if prefs.currentProfileId == p.id { prefs.currentProfileId = prefs.profiles.first?.id }
        savePrefs()
        activateCurrentProfile()
    }

    func publicKey() async -> String? { await backend.publicKey() }
    func createKey() async throws -> String { try await backend.createKey() }

    /// 6桁のコードでペアリングする。初めてのホストなら、途中で指紋を確かめる問いを出す。
    /// 失敗したら理由の文を返す（シートの中に出す。成功なら nil）
    func pair(code: String) async -> String? {
        if locked { return String(localized: "ロックを解除してから操作してください") }
        guard let s = store else { return String(localized: "接続先がありません") }
        pairing = true
        hostKeys.beginInteractive()
        defer {
            hostKeys.endInteractive()
            pairing = false
        }
        do {
            try await s.pair(code: code)
            showPairing = false
            return nil
        } catch is CancellationError {
            // 途中で背面に回った・接続先を替えたので、結果は捨てた（BoardStore.pair）
            return String(localized: "ペアリングを中断しました。PC で新しいコードを出して、もう一度入れてください")
        } catch {
            return error.localizedDescription
        }
    }

    /// QR コード（PC の「スマホから使う」）のリンクでつなぐ。Cloudflare 経由の接続先を足して（同じ URL ならそれを使い）、
    /// コードでペアリングする。replacing に今の Cloudflare 経由の接続先を渡すと、その URL を新しいものに替える
    /// （Quick Tunnel は PC のアプリを起動し直すたびに URL が変わるため）。
    /// 失敗したら理由の文を返す。新しく足した接続先は、つなげなければ消す（中途半端に残さない）
    func connectByQR(_ link: MobilePairLink, replacing replaceId: String? = nil) async -> String? {
        if locked { return String(localized: "ロックを解除してから操作してください") }
        let url = link.baseURL.absoluteString
        var isNew = false
        let p: ConnectionProfile
        if let id = replaceId, let old = prefs.profiles.first(where: { $0.id == id && $0.isTunnel }) {
            var changed = ConnectionProfile.tunnel(link.baseURL, id: old.id)
            changed.name = old.name
            p = changed
        } else if let same = prefs.profiles.first(where: { $0.isTunnel && $0.tunnelURL == url }) {
            p = same
        } else {
            p = ConnectionProfile.tunnel(link.baseURL)
            isNew = true
        }
        addProfile(p)
        let error = await pair(code: link.code)
        if error != nil, isNew, let added = prefs.profiles.first(where: { $0.id == p.id }) {
            await deleteProfile(added)
        }
        return error
    }

    /// 「もう一度つなぐ」（人の手が要る失敗で止めたとき・待っている間）
    func retryConnection() {
        guard let s = store else { return }
        Task { await s.retryNow() }
    }

    // MARK: - 前面・背面

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if stayOffline { return }
            Task { await store?.resume() }
            startPathMonitor()
        case .background:
            if prefs.lockOnLaunch { locked = true }
            pathMonitor?.cancel()
            pathMonitor = nil
            Task { await store?.suspend() }
        default:
            break
        }
    }

    func unlock() async {
        if await authenticator.authenticate(reason: String(localized: "Worktree Kanban を開きます")) {
            authUnavailableReason = nil
            locked = false
        } else {
            authUnavailableReason = authenticator.unavailableReason()
        }
    }

    /// ロック中に操作を送ろうとしたとき（ロック画面の下に残ったシートなどから）
    private func refuseWhileLocked() -> Bool {
        guard locked else { return false }
        alertMessage = String(localized: "ロックを解除してから操作してください")
        return true
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.pathChanged(path) }
        }
        m.start(queue: .main)
        pathMonitor = m
    }

    private func pathChanged(_ path: NWPath) {
        let interface = path.availableInterfaces.first?.type
        defer {
            lastPathStatus = path.status
            lastInterface = interface
        }
        // 回線が変わった（Wi-Fi から 5G など・つながった）ら、待たずにつなぎ直す
        guard lastPathStatus != nil, path.status == .satisfied else { return }
        if connection.isConnected {
            // つながっていても、前の回線の接続は黙って届かなくなるので、回線の種類が変わったら張り直す
            if interface != lastInterface { Task { await store?.reconnectNow() } }
        } else {
            Task { await store?.networkChanged() }
        }
    }

    // MARK: - ボード

    private func apply(_ snap: BoardSnapshot) {
        let boardChanged = snap.board != snapshot?.board
        // トークンが無効になった（BAD_TOKEN）ら、6桁のコードの入力に戻す
        if case .needsPairing(let message) = snap.connection, !message.isEmpty, !pairing, !showAddProfile, profile?.isDemo == false {
            if case .needsPairing = snapshot?.connection {} else { showPairing = true }
        }
        snapshot = snap
        if boardChanged { relayout() }
        if case .outcomeUnknown = snap.notice {
            alertMessage = StoreError.outcomeUnknown(channel: "").localizedDescription
            Task { await store?.clearNotice() }
        }
    }

    private func relayout() {
        guard let board = snapshot?.board, let rules else {
            layout = nil
            return
        }
        layout = try? rules.layout(board: board)
    }

    var board: Board? { snapshot?.board }
    var canOperate: Bool { snapshot?.canOperate ?? false }
    /// ギャラリーの中身（メモリにだけ持つ。端末には保存しない。接続先を替えたら捨てる）
    private let galleryCache: NSCache<NSString, GalleryBox> = {
        let c = NSCache<NSString, GalleryBox>()
        c.totalCostLimit = 80 * 1024 * 1024
        return c
    }()

    /// ギャラリーの1つ分の中身を読む（読んだものは覚えておく）。quietly なら失敗しても知らせない（一覧のマス）
    func galleryMedia(_ id: String, quietly: Bool) async -> GalleryMedia? {
        if let hit = galleryCache.object(forKey: id as NSString) { return hit.media }
        let read: @Sendable (BoardStore) async throws -> GalleryMedia = { try await $0.galleryRead(id: id) }
        guard let m = quietly ? await fetchQuietly(read) : await fetch(read) else { return nil }
        galleryCache.setObject(GalleryBox(m), forKey: id as NSString, cost: m.data?.count ?? 0)
        return m
    }

    /// この操作（channel）を今の経路で使えるか（Cloudflare 経由ではマージ・PR・完了が無い）
    func allows(_ channel: String) -> Bool { snapshot?.allows(channel) ?? true }
    var connection: ConnectionState { snapshot?.connection ?? .idle }
    /// 開いているタスクの会話（そのタスクを開いていなければ空）
    func logs(of cardId: String) -> [JSONValue] {
        snapshot?.openCardId == cardId ? snapshot?.openCardLogs ?? [] : []
    }

    func card(_ id: String) -> Card? { snapshot?.board?.card(id) }
    func info(_ id: String) -> BoardLayout.CardInfo? { layout?.cards[id] }

    /// 「あなた待ち」に並べるもの（全リポジトリの board.inbox と、全部のタブのリポジトリの計画の確認。古い順）
    var inboxEntries: [InboxEntry] {
        guard let b = snapshot?.board else { return [] }
        var out = b.inbox.map(InboxEntry.request)
        for c in b.pendingPlans {
            out.append(.plan(c))
        }
        return out.sorted { $0.at < $1.at }
    }

    /// 承認の入力の全文が届いていないか（「常に許可」を押せなくする）
    func isDetailCut(_ item: InboxItem) -> Bool {
        if let req = card(item.card.id)?.permissions.first(where: { $0.id == item.reqId }) { return req.detailCut }
        // 今のリポジトリでないカードは、ホストが切り詰めたしるし（4000 文字＋「…」）で見分ける
        return item.detail.utf16.count > 4000 && item.detail.hasSuffix("…")
    }

    func repoName(_ path: String) -> String {
        let n = (path as NSString).lastPathComponent
        return n.isEmpty ? path : n
    }

    var lastUpdatedText: String? {
        guard let d = snapshot?.lastUpdated else { return nil }
        let f = DateFormatter()
        f.locale = Locale.current
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(d) ? "Hm" : "MdHm")
        return f.string(from: d)
    }

    // MARK: - 操作

    /// 操作を送る。失敗したら文を出して false
    @discardableResult
    func run(_ key: String, _ op: @escaping (BoardStore) async throws -> Void) async -> Bool {
        if refuseWhileLocked() { return false }
        guard let s = store else { return false }
        guard canOperate else {
            alertMessage = TransportError.notConnected.localizedDescription
            return false
        }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await op(s)
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    func isBusy(_ key: String) -> Bool { busy.contains(key) }

    /// 値を返す操作（差分・下書きなど）
    func fetch<T: Sendable>(_ op: @escaping (BoardStore) async throws -> T) async -> T? {
        if refuseWhileLocked() { return nil }
        guard let s = store, canOperate else { return nil }
        do {
            return try await op(s)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// 失敗しても何も出さない（古いホスト・デモで使えない操作を試すとき）
    func fetchQuietly<T: Sendable>(_ op: @escaping (BoardStore) async throws -> T) async -> T? {
        guard !locked, let s = store, canOperate else { return nil }
        return try? await op(s)
    }

    /// 確認画面のあとに呼ぶ。本人かを確かめてから送る（マージ・PR の作成・「常に許可」）
    @discardableResult
    func runAuthenticated(_ key: String, reason: String, _ op: @escaping (BoardStore) async throws -> Void) async -> Bool {
        if refuseWhileLocked() { return false }
        guard await authenticator.authenticate(reason: reason) else {
            alertMessage = authenticator.unavailableReason() ?? String(localized: "本人の確認ができなかったので、送りませんでした")
            return false
        }
        return await run(key, op)
    }

    func openCard(_ id: String) {
        guard let s = store else { return }
        Task {
            do { try await s.openCard(id) } catch { /* 切れているときは、つながったら読み直す */ }
        }
    }

    func closeCard(_ id: String) {
        guard let s = store else { return }
        Task {
            if await s.current.openCardId == id { await s.closeCard() }
        }
    }

    func switchRepo(_ path: String) async {
        boardPath = []
        await run("repo") { try await $0.switchRepo(path: path) }
    }

    /// 通知からタスクを開く（ボードのタブに移る）
    func openFromNotification(_ n: BoardNotification) {
        selectedTab = .board
        if !n.cardId.isEmpty, card(n.cardId) != nil { boardPath = [n.cardId] }
        Task { await run("n:\(n.id)") { try await $0.markNotificationsRead(ids: [n.id]) } }
    }

    func chatItems(for card: Card, logs: [JSONValue]) -> [ChatItem] {
        guard let rules else { return [] }
        let items = (try? rules.chatItems(logs: logs, defaultAgent: card.agent, mode: .chat)) ?? []
        return items.enumerated().compactMap { ChatItem(index: $0.offset, raw: $0.element, rules: rules) }
    }
}

/// 「あなた待ち」の1件
enum InboxEntry: Identifiable, Hashable {
    case request(InboxItem)
    case plan(Card)

    var id: String {
        switch self {
        case .request(let i): return i.key
        case .plan(let c): return "plan:\(c.id)"
        }
    }

    var at: Double {
        switch self {
        case .request(let i): return i.at
        case .plan(let c): return c.finishedAt > 0 ? c.finishedAt : c.startedAt
        }
    }

    var cardId: String {
        switch self {
        case .request(let i): return i.card.id
        case .plan(let c): return c.id
        }
    }
}

/// 会話の1件（mobile/assets/chat-model.js の項目を、画面に出す形にしたもの）
struct ChatItem: Identifiable, Hashable {
    enum Kind: Hashable { case user, assistant, tool, notice, shell, other }
    let id: Int
    let kind: Kind
    let text: String
    /// ツールの名前（kind が tool のとき）
    let toolName: String
    /// ツールの結果
    let result: String
    let agent: String
    let time: Date?

    init?(index: Int, raw: JSONValue, rules: BoardRules) {
        id = index
        let type = raw["type"]?.stringValue ?? ""
        let entry = raw["entry"]
        agent = raw["agent"]?.stringValue ?? entry?["agent"]?.stringValue ?? ""
        let t = entry?["t"]?.doubleValue ?? 0
        time = t > 0 ? Date(timeIntervalSince1970: t / 1000) : nil
        switch type {
        case "user":
            kind = .user
            text = entry?["text"]?.stringValue ?? ""
            toolName = ""
            result = ""
        case "assistant":
            kind = .assistant
            text = entry?["text"]?.stringValue ?? ""
            toolName = ""
            result = ""
        case "tool":
            kind = .tool
            let line = entry?["text"]?.stringValue ?? ""
            let split: (name: String, args: String) = (try? rules.splitTool(line)) ?? (name: line, args: "")
            toolName = split.name
            text = split.args
            result = raw["result"]?["text"]?.stringValue ?? ""
        case "shell":
            kind = .shell
            toolName = ""
            text = entry?["text"]?.stringValue ?? ""
            result = raw["output"]?.stringValue ?? ""
        case "notice":
            kind = .notice
            text = entry?["text"]?.stringValue ?? ""
            toolName = ""
            result = ""
        default:
            return nil
        }
        if text.isEmpty && result.isEmpty && toolName.isEmpty { return nil }
    }

    init(id: Int, kind: Kind, text: String, agent: String = "", toolName: String = "", result: String = "", time: Date? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.agent = agent
        self.toolName = toolName
        self.result = result
        self.time = time
    }

    /// エージェントの発言のうち、頭にアイコンと名前を出すものの id。
    /// あなたの発言のあと・話すエージェントが替わったときだけ出し、同じエージェントが続くとき
    /// （間にツール・シェル・お知らせの行が挟まっても）は出さない。agent が空の発言は defaultAgent とみなす
    static func assistantHeads(_ items: [ChatItem], defaultAgent: String) -> Set<Int> {
        var heads = Set<Int>()
        var last: String?
        for item in items {
            switch item.kind {
            case .user:
                last = nil
            case .assistant:
                let who = item.agent.isEmpty ? defaultAgent : item.agent
                if who != last { heads.insert(item.id) }
                last = who
            case .tool, .shell, .notice, .other:
                break
            }
        }
        return heads
    }
}

/// 起動のときの指定（スクリーンショット・UI の確かめ用。-WKDemo YES のように渡す）
struct LaunchOptions {
    var forceDemo = false
    var skipLock = false
    var offline = false
    var tab: AppModel.Tab?
    var openCard: String?
    var detailMode: String?
    var sheet: String?

    static func fromDefaults(_ d: UserDefaults = .standard) -> LaunchOptions {
        var o = LaunchOptions()
        // 製品の版では使わない（起動時の Face ID を飛ばせないように）
        #if DEBUG
        o.forceDemo = d.bool(forKey: "WKDemo")
        o.skipLock = d.bool(forKey: "WKNoLock")
        o.offline = d.bool(forKey: "WKOffline")
        o.tab = d.string(forKey: "WKTab").flatMap(AppModel.Tab.init(rawValue:))
        o.openCard = d.string(forKey: "WKOpenCard")
        o.detailMode = d.string(forKey: "WKDetailMode")
        o.sheet = d.string(forKey: "WKSheet")
        #endif
        return o
    }
}

/// NSCache に入れるための箱
final class GalleryBox {
    let media: GalleryMedia
    init(_ media: GalleryMedia) { self.media = media }
}
