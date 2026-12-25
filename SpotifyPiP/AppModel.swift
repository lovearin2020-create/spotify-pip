import SwiftUI
import Combine

/// 앱 전체를 묶는 곳: Spotify, 가사, PiP, 설정
@MainActor
final class AppModel: ObservableObject {
    let settings = AppSettings()
    let spotify = SpotifyService()
    let lyrics = LyricsService()
    let pip = PiPManager()
    let account = AccountService()

    @Published private(set) var art: UIImage? = nil
    private var artURL: String? = nil
    private var bag = Set<AnyCancellable>()

    init() {
        lyrics.sources = { [unowned self] in self.settings.enabledSources }

        // 하위 객체가 바뀌면 화면도 새로 그립니다.
        for p in [settings.objectWillChange, spotify.objectWillChange, lyrics.objectWillChange, pip.objectWillChange, account.objectWillChange] {
            p.receive(on: RunLoop.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }

        spotify.$track
            .receive(on: RunLoop.main)
            .sink { [weak self] t in self?.trackChanged(t) }
            .store(in: &bag)

        settings.$sources
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.lyrics.sourcesChanged() }
            .store(in: &bag)

        settings.$autoPiP
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.pip.setAutoStart(on) }
            .store(in: &bag)

        account.$storedPlan
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.planChanged() } }
            .store(in: &bag)

        pip.state = { [unowned self] in self.renderState() }
        pip.onSetPlaying = { [unowned self] play in self.spotify.setPlaying(play) }
    }

    func start() {
        pip.setup(autoStart: settings.autoPiP)
        spotify.start()
        account.start()
    }

    private func trackChanged(_ t: Track?) {
        pip.playbackChanged(paused: !(t?.playing ?? false))
        if let t, account.plan.lyrics { lyrics.request(t) } else { lyrics.clear() }
        let url = t?.imageUrl
        if url != artURL {
            artURL = url
            art = nil
            guard let url, let u = URL(string: url) else { return }
            Task {
                guard let res = try? await HTTP.session.data(from: u), let img = UIImage(data: res.0) else { return }
                if self.artURL == url { self.art = img }
            }
        }
    }

    func renderState() -> RenderState {
        var notice: String? = nil
        let plan = account.plan
        if !account.loggedIn { notice = "앱에서 LyricOverlay 계정으로 로그인해 주세요." }
        else if !spotify.loggedIn { notice = "앱에서 Spotify에 로그인해 주세요." }
        else if let l = spotify.limitText { notice = l }
        // Free 는 곡 정보만, 기본 테마로 보여 줍니다.
        return RenderState(track: account.loggedIn && spotify.loggedIn ? spotify.track : nil,
                           art: plan.albumArt ? art : nil,
                           lyrics: plan.lyrics ? lyrics.current : nil,
                           theme: plan.themes ? settings.theme : Themes.all[0],
                           layout: plan.lyrics ? settings.layout : .info,
                           offsetMs: Int(settings.offsetMs), notice: notice)
    }

    /// 요금제가 바뀌면 지금 곡 가사를 다시 찾습니다.
    func planChanged() {
        if account.plan.lyrics, let t = spotify.track { lyrics.request(t) }
    }

    var lyricsStatusText: String {
        guard let t = spotify.track else { return "" }
        if !account.plan.lyrics { return "가사는 Pro 요금제부터 볼 수 있습니다." }
        guard let L = lyrics.current, L.trackId == t.id else { return "가사를 기다리고 있습니다." }
        let from = L.source.flatMap { Providers.names[$0] }.map { "\($0)에서 " } ?? ""
        var s: String
        switch L.status {
        case .loading: s = "가사를 찾고 있습니다."
        case .synced: s = "\(from)가사를 찾았습니다. (\(L.lines.count)줄)"
        case .plain: s = "\(from)시간 정보가 없는 가사만 찾아서 표시하지 않습니다."
        case .instrumental: s = "연주곡이라 가사가 없습니다."
        case .notfound: s = "켜 둔 검색처에서 이 곡의 가사를 찾지 못했습니다."
        case .error: s = "가사 서버에 연결하지 못했습니다."
        }
        if let d = L.detail, L.status != .synced { s += " (\(d))" }
        return s
    }
}
