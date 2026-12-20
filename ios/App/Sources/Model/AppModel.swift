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
        let storeProfileId = next.id
        updatesTask = Task { [weak self] in
            for await snap in await s.updates() {
                guard let self else { return }
                self.apply(snap, profileId: storeProfileId)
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

    /// SSH の接続先を足す（設定の「SSH の接続先を追加」）。user@host:port が同じ接続先がもうあれば、増やさずにそれを置き換える
    /// （名前を空にしたときは前の名前を、覚えた PC の目印はそのまま残す）。
    /// 返すのは使った接続先の id と、前からあった接続先か（あったものは、つながらないまま閉じても消さない）
    /// owned は、この入力の画面が前に新しく足した接続先の id（入れ直して押し直したとき）。それだけは別のアドレスでも置き換え、
    /// ほかの接続先は、アドレスが違えば上書きしない（前からある接続先につなげず、アドレスを直して押し直したとき）
    /// 前からある接続先は、ここでは書き換えない（選んでつなぐだけ）。入れた名前は、つながってから applySSHName で付ける
    /// （認証に失敗してキャンセルしても、前の設定のまま残す）
    @discardableResult
    func addSSHProfile(_ p: ConnectionProfile, owned: String? = nil) async -> (id: String, existed: Bool) {
        var p = p
        let sameAddress = prefs.profiles.first(where: { $0.sameSSHAddress(as: p) })
        let ownedProfile = owned.flatMap { id in prefs.profiles.first(where: { $0.id == id }) }
        if let old = sameAddress, old.id != owned {
            if let mine = ownedProfile { await forgetProfile(mine) }
            addProfile(old)
            return (old.id, true)
        } else if let old = sameAddress {
            p.id = old.id
            if p.name.isEmpty { p.name = old.name }
            if p.pcId == nil { p.pcId = old.pcId }
        } else if let mine = ownedProfile {
            // 自分で足した接続先のアドレスを直した。前のアドレスで覚えた PC の目印は使わない
            p.id = mine.id
            p.pcId = nil
        } else if prefs.profiles.contains(where: { $0.id == p.id }) {
            // 前からある別のアドレスの接続先の id。上書きせず、新しく足す
            p.id = UUID().uuidString
            p.pcId = nil
        }
        // 自分で足した接続先から、前からある同じアドレスの接続先に乗り換えたら、自分で足した方は消す（中途半端に残さない）
        if let mine = ownedProfile, mine.id != p.id { await forgetProfile(mine) }
        addProfile(p)
        return (p.id, false)
    }

    /// 前からある SSH の接続先につながったあと、入れた名前を付ける（空なら前の名前のまま）
    func applySSHName(_ name: String, to id: String) {
        guard !name.isEmpty, prefs.profiles.first(where: { $0.id == id })?.name != name else { return }
        updateProfileInPlace(id) { $0.name = name }
    }

    /// SSH の入力の画面を、つながらないまま閉じたとき。自分で足した接続先は消し、選んでいた接続先に戻す
    func cancelSSHProfile(id: String, added: Bool, previousCurrent: String?) async {
        if added, let p = prefs.profiles.first(where: { $0.id == id }) { await forgetProfile(p) }
        if let previousCurrent, prefs.profiles.contains(where: { $0.id == previousCurrent }), prefs.currentProfileId != previousCurrent {
            selectProfile(previousCurrent)
        }
    }

    /// QR コードを読んだとき、置き換えるか新しく足すかを人に聞く必要がある接続先。聞かなくてよいなら空。
    /// - 同じ URL の接続先がある・置き換える接続先が決まっている → 聞かない
    /// - QR に PC の目印があり、同じ目印の接続先がある → 自動で置き換えるので聞かない
    /// - QR に目印がある（新しい版の PC）→ どの PC か分からない接続先（前の版で足した、目印の無いもの）だけを出す
    /// - QR に目印が無い（前の版の PC）→ Cloudflare 経由の接続先を全部出す
    func qrReplaceCandidates(for link: MobilePairLink, replacing replaceId: String? = nil) -> [ConnectionProfile] {
        guard replaceId == nil else { return [] }
        let url = link.baseURL.absoluteString
        let tunnels = prefs.profiles.filter(\.isTunnel)
        if tunnels.contains(where: { $0.tunnelURL == url }) { return [] }
        guard let pcId = link.pcId else { return tunnels }
        if tunnels.contains(where: { $0.pcId == pcId }) { return [] }
        return tunnels.filter { $0.pcId == nil }
    }

    /// つないだ PC の目印を今の接続先に覚え、同じ PC・同じつなぎ方の古い接続先を片付ける（QR を読み直すたびに増えないように）
    /// profileId は、その pcId を受け取った接続先。処理するときに今の接続先と違えば（切り替えた直後）何もしない
    private func rememberPcId(_ pcId: String?, for profileId: String) async {
        guard let pcId, !pcId.isEmpty, !prefs.demoMode, var current = profile, current.id == profileId, !current.isDemo,
              prefs.profiles.contains(where: { $0.id == current.id }) else { return }
        if current.pcId != pcId {
            current.pcId = pcId
            updateProfileInPlace(current.id) { $0.pcId = pcId }
        }
        // ロック中は消さない（次にボードが届いたときに片付ける）
        if locked { return }
        let stale = prefs.profiles.filter { ConnectionProfile.isSamePcDuplicate($0, of: current, pcId: pcId) }
        for old in stale {
            // 消している間に接続先を切り替えたら、そこでやめる
            guard profile?.id == profileId else { return }
            await deleteProfile(old)
        }
    }

    func selectProfile(_ id: String) {
        prefs.currentProfileId = id
        prefs.demoMode = false
        savePrefs()
        activateCurrentProfile()
    }

    func deleteProfile(_ p: ConnectionProfile) async {
        if refuseWhileLocked() { return }
        await forgetProfile(p)
    }

    /// 接続先を消す（ロック中でも消す）。人が一覧から消すときは deleteProfile（ロック中は断る）。
    /// これは、つなげなかった QR・SSH の接続先や、同じ PC と確かめた古い接続先の後始末に使う
    /// （ペアリングの途中で背面に回ってロックされても、中途半端な接続先を残さない）
    private func forgetProfile(_ p: ConnectionProfile) async {
        guard prefs.profiles.contains(where: { $0.id == p.id }) else { return }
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
        await pairReadingPcId(code: code).error
    }

    /// pair と同じ。成功したら、つないだ PC の目印（前の版の PC なら nil）も返す
    private func pairReadingPcId(code: String) async -> (error: String?, pcId: String?) {
        if locked { return (String(localized: "ロックを解除してから操作してください"), nil) }
        guard let s = store else { return (String(localized: "接続先がありません"), nil) }
        pairing = true
        hostKeys.beginInteractive()
        defer {
            hostKeys.endInteractive()
            pairing = false
        }
        do {
            let pcId = try await s.pair(code: code)
            showPairing = false
            return (nil, pcId)
        } catch is CancellationError {
            // 途中で背面に回った・接続先を替えたので、結果は捨てた（BoardStore.pair）
            return (String(localized: "ペアリングを中断しました。PC で新しいコードを出して、もう一度入れてください"), nil)
        } catch {
            return (error.localizedDescription, nil)
        }
    }

    /// QR コード（PC の「スマホから使う」）のリンクでつなぐ。同じ URL の接続先があればそれを使う。
    /// 置き換える候補（QR の PC の目印 pc= と同じ目印の接続先か、replacing で選んだ接続先）があるときも、
    /// まず新しい接続先としてペアリングし、つないだ PC が返す目印で同じ PC だと確かめてから、古い接続先を消して名前を引き継ぐ。
    /// 目印が食い違えば（別の PC）、古い接続先は残す。つなげなければ、新しい接続先を消して元のままにする（中途半端に残さない）
    func connectByQR(_ link: MobilePairLink, replacing replaceId: String? = nil) async -> String? {
        if locked { return String(localized: "ロックを解除してから操作してください") }
        let url = link.baseURL.absoluteString
        if let same = prefs.profiles.first(where: { $0.isTunnel && $0.tunnelURL == url }) {
            addProfile(same)
            return await pair(code: link.code)
        }
        let candidate = replaceId.flatMap { id in prefs.profiles.first(where: { $0.id == id && $0.isTunnel }) }
            ?? link.pcId.flatMap { id in prefs.profiles.first(where: { $0.isTunnel && $0.pcId == id }) }
        let before = prefs.currentProfileId
        let p = ConnectionProfile.tunnel(link.baseURL)
        addProfile(p)
        let result = await pairReadingPcId(code: link.code)
        if let error = result.error {
            if let added = prefs.profiles.first(where: { $0.id == p.id }) { await forgetProfile(added) }
            if let before, prefs.profiles.contains(where: { $0.id == before }), prefs.currentProfileId != before { selectProfile(before) }
            return error
        }
        if let old = candidate, prefs.profiles.contains(where: { $0.id == old.id }),
           Self.isSamePc(old: old.pcId, connected: result.pcId, chosen: replaceId == old.id) {
            updateProfileInPlace(p.id) {
                $0.name = old.name
                if $0.pcId == nil { $0.pcId = result.pcId }
            }
            await forgetProfile(old)
        }
        return nil
    }

    /// 置き換える候補の接続先（目印 old）が、今つないだ PC（目印 connected）と同じ PC とみなせるか。
    /// - 人が選んだ候補（chosen。qrReplaceCandidates から選んだもの・トークンの入れ直し）: 両方に目印があって食い違うときだけ断る
    ///   （どちらかに目印が無ければ、確かめようがないので、人の選んだとおりに置き換える）
    /// - QR の目印で自動で見つけた候補: つないだ PC が同じ目印を返したときだけ置き換える
    nonisolated static func isSamePc(old: String?, connected: String?, chosen: Bool) -> Bool {
        if chosen {
            guard let old, let connected else { return true }
            return old == connected
        }
        guard let old else { return false }
        return connected == old
    }

    /// 接続先の項目を、つなぎ直さずに書き換える（名前・PC の目印）
    private func updateProfileInPlace(_ id: String, _ change: (inout ConnectionProfile) -> Void) {
        guard let i = prefs.profiles.firstIndex(where: { $0.id == id }) else { return }
        change(&prefs.profiles[i])
        // 今の接続先なら profile も替えて、activateCurrentProfile がつなぎ直さないようにする
        if profile?.id == id { profile = prefs.profiles[i] }
        savePrefs()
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

    /// profileId は、このスナップショットを出した BoardStore の接続先（切り替えた直後に、前の接続先の様子を今の接続先に混ぜない）
    private func apply(_ snap: BoardSnapshot, profileId: String) {
        let boardChanged = snap.board != snapshot?.board
        // トークンが無効になった（BAD_TOKEN）ら、6桁のコードの入力に戻す
        if case .needsPairing(let message) = snap.connection, !message.isEmpty, !pairing, !showAddProfile, profile?.isDemo == false {
            if case .needsPairing = snapshot?.connection {} else { showPairing = true }
        }
        snapshot = snap
        if snap.connection.isConnected, let pcId = snap.pcId, let current = profile, current.id == profileId, !current.isDemo {
            let known = current.pcId == pcId
            let hasStale = prefs.profiles.contains { ConnectionProfile.isSamePcDuplicate($0, of: current, pcId: pcId) }
            if !known || hasStale { Task { await rememberPcId(pcId, for: profileId) } }
        }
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
