import Foundation
import SwiftUI

/// LyricOverlay 계정 (PC 프로그램과 같은 계정, 같은 요금제)
///  - Free: 곡 제목, 가수, 재생 바만 (기본 테마)
///  - Pro 이상: 가사, 앨범 아이콘, 추천 색 테마
enum Plan: String {
    case free, pro, max, streamer

    var name: String {
        switch self {
        case .free: return "Free"
        case .pro: return "Pro"
        case .max: return "Max"
        case .streamer: return "Streamer"
        }
    }
    var lyrics: Bool { self != .free }
    var albumArt: Bool { self != .free }
    var themes: Bool { self != .free }
}

@MainActor
final class AccountService: ObservableObject {
    // PC 프로그램과 같은 서버 (공개 키만 넣습니다)
    static let serverURL = "https://vqeiyxnabppvqerlozeh.supabase.co"
    static let publicKey = "sb_publishable_60JtTJuoS6CMu0W6FTickQ_P0ivqRCL"
    static let contactURL = URL(string: "https://open.kakao.com/o/sMGDBxVi")!
    static let offlineGrace: TimeInterval = 3 * 24 * 3600   // 서버에 못 닿아도 마지막 확인 뒤 3일까지는 그 요금제로

    struct Session: Codable {
        var access: String
        var refresh: String
        var expiresAt: Date
        var email: String
    }

    @Published private(set) var session: Session?
    @Published private(set) var storedPlan: Plan = .free
    @Published private(set) var planUntil: Date? = nil
    @Published private(set) var trial = false
    @Published private(set) var checkedAt: Date? = nil
    @Published var busy = false
    @Published var message: String? = nil
    @Published var pendingEmail: String? = nil      // 가입 인증번호를 기다리는 이메일

    private let d = UserDefaults.standard
    private var timer: Timer?

    init() {
        if let data = Keychain.load("lo-session"), let s = try? JSONDecoder().decode(Session.self, from: data) { session = s }
        storedPlan = Plan(rawValue: d.string(forKey: "lo.plan") ?? "") ?? .free
        planUntil = d.object(forKey: "lo.planUntil") as? Date
        trial = d.bool(forKey: "lo.trial")
        checkedAt = d.object(forKey: "lo.checkedAt") as? Date
    }

    var loggedIn: Bool { session != nil }

    /// 지금 쓸 수 있는 요금제
    var plan: Plan {
        guard loggedIn else { return .free }
        if let c = checkedAt, Date().timeIntervalSince(c) > Self.offlineGrace { return .free }
        if storedPlan != .free, let u = planUntil, u < Date() { return .free }
        return storedPlan
    }

    func start() {
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    // ───────── 서버 요청 ─────────

    private func request(_ path: String, body: [String: Any], token: String? = nil) async throws -> (Int, Any?) {
        var req = URLRequest(url: URL(string: Self.serverURL + path)!)
        req.httpMethod = "POST"
        req.setValue(Self.publicKey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await HTTP.session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    private func authError(_ code: Int, _ j: Any?) -> String {
        let c = str(dig(j, "error_code")) ?? str(dig(j, "code")) ?? str(dig(j, "error")) ?? ""
        let m = str(dig(j, "msg")) ?? str(dig(j, "message")) ?? str(dig(j, "error_description")) ?? ""
        if code == 429 || c.contains("rate_limit") { return "요청이 너무 많습니다. 잠시 뒤에 다시 시도해 주세요." }
        if c == "email_not_confirmed" || m.lowercased().contains("not confirmed") { return "EMAIL_NOT_CONFIRMED" }
        if c == "invalid_credentials" || m.lowercased().contains("invalid login") { return "이메일 또는 비밀번호가 맞지 않습니다." }
        if c == "user_already_exists" || c == "email_exists" { return "이미 가입된 이메일입니다. 로그인해 주세요." }
        if c == "weak_password" || m.lowercased().contains("password should") { return "비밀번호가 너무 짧거나 쉽습니다. 6자 이상으로 정해 주세요." }
        if c == "otp_expired" || m.lowercased().contains("expired or is invalid") { return "인증번호가 맞지 않거나 만료되었습니다. 다시 확인해 주세요." }
        if c == "validation_failed" || c == "email_address_invalid" { return "이메일 형식이 올바르지 않습니다." }
        return m.isEmpty ? "요청이 실패했습니다. (HTTP \(code))" : "요청이 실패했습니다. (\(m))"
    }

    private func setSession(_ j: Any?, email: String) {
        guard let access = str(dig(j, "access_token")), let refresh = str(dig(j, "refresh_token")) else { return }
        let exp = num(dig(j, "expires_in")) ?? 3600
        let s = Session(access: access, refresh: refresh, expiresAt: Date().addingTimeInterval(exp), email: str(dig(j, "user", "email")) ?? email)
        session = s
        if let data = try? JSONEncoder().encode(s) { Keychain.save(data, key: "lo-session") }
    }

    private func accessToken() async -> String? {
        guard let s = session else { return nil }
        if s.expiresAt.timeIntervalSinceNow > 60 { return s.access }
        guard let r = try? await request("/auth/v1/token?grant_type=refresh_token", body: ["refresh_token": s.refresh]) else { return nil }
        if r.0 == 200 { setSession(r.1, email: s.email); return session?.access }
        if r.0 == 400 || r.0 == 401 || r.0 == 403 { clear(message: "로그인이 만료되었습니다. 다시 로그인해 주세요.") }
        return nil
    }

    // ───────── 로그인과 가입 ─────────

    func login(email: String, password: String) async {
        busy = true; defer { busy = false }
        message = nil
        do {
            let (code, j) = try await request("/auth/v1/token?grant_type=password", body: ["email": email, "password": password])
            if code != 200 {
                let e = authError(code, j)
                if e == "EMAIL_NOT_CONFIRMED" {
                    _ = try? await request("/auth/v1/resend", body: ["type": "signup", "email": email])
                    pendingEmail = email
                    message = "이메일 인증이 아직 끝나지 않았습니다. 인증번호를 다시 보냈습니다."
                } else { message = e }
                return
            }
            setSession(j, email: email)
            await refresh()
        } catch { message = "서버에 연결하지 못했습니다. 인터넷 연결을 확인해 주세요." }
    }

    func signUp(email: String, password: String) async {
        busy = true; defer { busy = false }
        message = nil
        do {
            let (code, j) = try await request("/auth/v1/signup", body: ["email": email, "password": password])
            if code != 200 { message = authError(code, j); return }
            if str(dig(j, "access_token")) != nil { setSession(j, email: email); await refresh(); return }
            pendingEmail = email
            message = "\(email) 주소로 인증번호를 보냈습니다. 메일이 안 보이면 스팸함도 확인해 주세요."
        } catch { message = "서버에 연결하지 못했습니다. 인터넷 연결을 확인해 주세요." }
    }

    func verify(code: String) async {
        guard let email = pendingEmail else { return }
        busy = true; defer { busy = false }
        let token = code.filter(\.isNumber)
        do {
            var (c, j) = try await request("/auth/v1/verify", body: ["type": "signup", "email": email, "token": token])
            if c != 200 { (c, j) = try await request("/auth/v1/verify", body: ["type": "email", "email": email, "token": token]) }
            if c != 200 { message = authError(c, j); return }
            setSession(j, email: email)
            pendingEmail = nil
            message = nil
            await refresh()
        } catch { message = "서버에 연결하지 못했습니다. 인터넷 연결을 확인해 주세요." }
    }

    func cancelVerify() { pendingEmail = nil; message = nil }

    func logout() {
        if let s = session {
            Task { _ = try? await request("/auth/v1/logout", body: [:], token: s.access) }
        }
        clear(message: nil)
    }

    private func clear(message m: String?) {
        session = nil
        Keychain.delete("lo-session")
        storedPlan = .free
        planUntil = nil
        trial = false
        checkedAt = nil
        for k in ["lo.plan", "lo.planUntil", "lo.trial", "lo.checkedAt"] { d.removeObject(forKey: k) }
        message = m
    }

    // ───────── 요금제 ─────────

    func refresh() async {
        guard let token = await accessToken() else { return }
        guard let r = try? await request("/rest/v1/rpc/get_entitlement", body: [:], token: token), r.0 == 200 else { return }
        let j = r.1
        storedPlan = Plan(rawValue: str(dig(j, "plan")) ?? "") ?? .free
        if let u = str(dig(j, "plan_until")) { planUntil = Self.parseDate(u) } else { planUntil = nil }
        trial = truthy(dig(j, "trial"))
        checkedAt = Date()
        d.set(storedPlan.rawValue, forKey: "lo.plan")
        d.set(planUntil, forKey: "lo.planUntil")
        d.set(trial, forKey: "lo.trial")
        d.set(checkedAt, forKey: "lo.checkedAt")
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let x = f.date(from: s) { return x }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    var untilText: String? {
        guard plan != .free else { return nil }
        guard let u = planUntil else { return "기한 없음" }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: u)
        let left = max(0, Int(ceil(u.timeIntervalSinceNow / 86400)))
        return "\(c.year ?? 0)년 \(c.month ?? 0)월 \(c.day ?? 0)일까지 (\(left)일 남음)"
    }
}
