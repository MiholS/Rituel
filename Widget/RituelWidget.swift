import WidgetKit
import SwiftUI
import AppIntents
import Security
import CommonCrypto
import UIKit

// MARK: - Data shared by the app (when the signing certificate allows it)

struct DayInfo: Codable {
    let date: String      // yyyy-MM-dd
    let kind: String      // retinol | argile | shave | rest
    let title: String
    let sub: String
    let aza: Bool         // azelaic acid that morning
    let uv: Double?
}

struct Feed: Codable {
    let gen: Double
    let streak: Int
    let nextShave: String?
    let days: [DayInfo]
}

let dayKey: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone.current
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

enum SharedStore {
    static var groupID: String {
        if let alt = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String], let first = alt.first {
            return first
        }
        return "group.com.mihol.rituel"
    }

    static var appBundleID: String {
        let bid = Bundle.main.bundleIdentifier ?? "com.mihol.rituel.widget"
        var parts = bid.components(separatedBy: ".")
        if parts.count > 1 { parts.removeLast() }
        return parts.joined(separator: ".")
    }

    static func teamPrefix() -> String? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "rituel.probe.widget",
                                   kSecAttrAccount as String: "probe"]
        var q = base
        q[kSecReturnAttributes as String] = true
        var res: CFTypeRef?
        var st = SecItemCopyMatching(q as CFDictionary, &res)
        if st == errSecItemNotFound {
            var a = base
            a[kSecValueData as String] = Data("1".utf8)
            a[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            a[kSecReturnAttributes as String] = true
            st = SecItemAdd(a as CFDictionary, &res)
        }
        guard st == errSecSuccess, let attrs = res as? [String: Any],
              let g = attrs[kSecAttrAccessGroup as String] as? String,
              let dot = g.firstIndex(of: ".") else { return nil }
        return String(g[..<dot])
    }

    static func fromGroup() -> Feed? {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil,
              let raw = UserDefaults(suiteName: groupID)?.string(forKey: "widget"),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Feed.self, from: data)
    }

    static func fromKeychain() -> Feed? {
        guard let p = teamPrefix() else { return nil }
        for group in ["\(p).rituel.shared", "\(p).\(appBundleID)"] {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "rituel",
                                    kSecAttrAccount as String: "widget",
                                    kSecAttrAccessGroup as String: group,
                                    kSecReturnData as String: true]
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
               let f = try? JSONDecoder().decode(Feed.self, from: d) {
                return f
            }
        }
        return nil
    }

    static func feed() -> Feed? { fromGroup() ?? fromKeychain() }
}

// MARK: - Online relay (encrypted, works with any certificate)

enum SyncState: String {
    case ok, noCode, network, empty, decrypt
    var label: String {
        switch self {
        case .ok: return ""
        case .noCode: return "Synchro : entre le code de l'app"
        case .network: return "Synchro : pas de réseau"
        case .empty: return "Synchro : rien reçu, ouvre l'app"
        case .decrypt: return "Synchro : code incorrect"
        }
    }
}

enum Remote {
    /// Normalised pairing code (letters/digits only, upper-case).
    static func clean(_ code: String?) -> String? {
        guard let c = code?.uppercased().filter({ $0.isLetter || $0.isNumber }), c.count >= 6 else { return nil }
        return String(c)
    }

    static func sha(_ s: String) -> Data {
        let d = Data(s.utf8)
        var h = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        d.withUnsafeBytes { p in _ = CC_SHA256(p.baseAddress, CC_LONG(d.count), &h) }
        return Data(h)
    }

    static func topic(_ secret: String) -> String {
        let hex = sha("topic|" + secret).map { String(format: "%02x", $0) }.joined()
        return "rituel_" + String(hex.prefix(28))
    }

    static func decrypt(_ b64: String, secret: String) -> Data? {
        guard let all = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines)), all.count > 16 else { return nil }
        let key = sha("key|" + secret)
        let iv = Data(all.prefix(16))
        let ct = Data(all.dropFirst(16))
        var out = Data(count: ct.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var outLen = 0
        let st: CCCryptorStatus = out.withUnsafeMutableBytes { o in
            ct.withUnsafeBytes { c in
                iv.withUnsafeBytes { i in
                    key.withUnsafeBytes { k in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, kCCKeySizeAES256, i.baseAddress,
                                c.baseAddress, ct.count, o.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard st == CCCryptorStatus(kCCSuccess) else { return nil }
        out.count = outLen
        return out
    }

    static let cacheKey = "rituel.widget.remoteFeed"

    static func cached() -> Feed? {
        guard let d = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        return try? JSONDecoder().decode(Feed.self, from: d)
    }

    static func fetch(code: String?) async -> (Feed?, SyncState) {
        guard let secret = clean(code) else { return (nil, .noCode) }
        guard let url = URL(string: "https://ntfy.sh/\(topic(secret))/json?poll=1&since=all") else { return (nil, .network) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        let session = URLSession(configuration: cfg)
        guard let (data, _) = try? await session.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return (cached(), .network) }
        var best: Feed? = nil
        var bestPlain: Data? = nil
        var sawMessage = false
        for line in text.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  (o["event"] as? String) == "message",
                  let m = o["message"] as? String else { continue }
            sawMessage = true
            guard let plain = decrypt(m, secret: secret),
                  let f = try? JSONDecoder().decode(Feed.self, from: plain) else { continue }
            if best == nil || f.gen >= best!.gen { best = f; bestPlain = plain }
        }
        guard let f = best, let plain = bestPlain else {
            return (cached(), sawMessage ? .decrypt : .empty)
        }
        if let c = cached(), c.gen > f.gen { return (c, .ok) }
        UserDefaults.standard.set(plain, forKey: cacheKey)
        return (f, .ok)
    }
}

// MARK: - Widget's own shave log (works with any certificate)

enum ShaveLog {
    static let key = "rituel.widget.shaves"
    static var dates: [String] {
        get { UserDefaults.standard.stringArray(forKey: key) ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue)).sorted(), forKey: key) }
    }
    static func toggleToday() {
        let t = dayKey.string(from: Date())
        var d = dates
        if let i = d.firstIndex(of: t) { d.remove(at: i) } else { d.append(t) }
        dates = d
    }
    static var shavedToday: Bool { dates.contains(dayKey.string(from: Date())) }
}

// MARK: - Same planning rules as the app

struct Engine {
    let recorded: Set<String>
    let interval: Int
    private let cal = Calendar.current
    private var plan: Set<String> = []

    // 0 = Monday … 6 = Sunday
    private static let actives: [String?] = ["retinol", nil, "argile", nil, nil, "retinol", nil]
    private static let azaDays: [Bool] = [false, true, false, false, true, false, false]

    init(recorded: Set<String>, interval: Int) {
        self.recorded = recorded
        self.interval = (interval == 5) ? 5 : 4
        let today = cal.startOfDay(for: Date())
        let t = dayKey.string(from: today)
        let past = recorded.filter { $0 <= t }.sorted()
        var next: Date
        if let last = past.last, let ld = dayKey.date(from: last) {
            next = nextFrom(ld)
            if dayKey.string(from: next) < t {
                next = today
                if wd(next) == 4 { next = add(next, 1) }
            }
        } else {
            next = today
            if wd(next) == 4 { next = add(next, 1) }
        }
        var out: Set<String> = []
        if past.last == t { out.insert(t) }
        var c = next
        for _ in 0..<40 {
            out.insert(dayKey.string(from: c))
            c = nextFrom(c)
        }
        plan = out
    }

    func wd(_ d: Date) -> Int { (cal.component(.weekday, from: d) + 5) % 7 }
    func add(_ d: Date, _ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: cal.startOfDay(for: d)) ?? d }

    func nextFrom(_ d: Date) -> Date {
        for n in [interval, interval == 4 ? 5 : 4] {
            let x = add(d, n)
            if wd(x) != 4 { return x }        // never on Friday
        }
        return add(d, interval + 1)
    }

    func isShave(_ d: Date) -> Bool {
        let s = dayKey.string(from: d), t = dayKey.string(from: Date())
        if s < t { return recorded.contains(s) }
        return recorded.contains(s) || plan.contains(s)
    }

    func day(_ d: Date) -> DayInfo {
        let k = dayKey.string(from: d)
        let w = wd(d)
        let prev = add(d, -1)
        let sh = isShave(d), prevSh = isShave(prev)
        var a = Engine.actives[w]
        if sh {
            a = nil
        } else if a == nil && prevSh, let pa = Engine.actives[wd(prev)] {
            a = pa
        }
        let aza = Engine.azaDays[w] && !prevSh
        if sh {
            return DayInfo(date: k, kind: "shave", title: "Rasage", sub: "Après la douche · aucun actif", aza: aza, uv: nil)
        }
        if a == "retinol" {
            return DayInfo(date: k, kind: "retinol", title: "Rétinol", sub: "20 min après la douche", aza: aza, uv: nil)
        }
        if a == "argile" {
            return DayInfo(date: k, kind: "argile", title: "Masque argile", sub: "5–10 min, rincer avant séchage", aza: aza, uv: nil)
        }
        return DayInfo(date: k, kind: "rest", title: "Récupération", sub: "Avène généreuse, sans actif", aza: aza, uv: nil)
    }

    func nextShaveIn(from d: Date) -> Int? {
        let start = cal.startOfDay(for: d)
        let isToday = dayKey.string(from: start) == dayKey.string(from: Date())
        for i in 0..<10 {
            if i == 0 && isToday && ShaveLog.shavedToday { continue }
            if isShave(add(start, i)) { return i }
        }
        return nil
    }
}

// MARK: - Intents (iOS 17+)

struct RituelConfig: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Synchronisation"
    static var description = IntentDescription("Colle le code affiché dans l'app pour synchroniser le widget.")

    @Parameter(title: "Code de synchro (app › Semaine › Sauvegarde)")
    var code: String?

    @Parameter(title: "Dernier rasage (seulement sans synchro)")
    var lastShave: Date?

    @Parameter(title: "Intervalle en jours (4 ou 5)", default: 4)
    var interval: Int
}

struct MarkShavedIntent: AppIntent {
    static var title: LocalizedStringResource = "Rasé ce soir"
    static var description = IntentDescription("Enregistre le rasage de ce soir dans le widget.")
    func perform() async throws -> some IntentResult {
        ShaveLog.toggleToday()
        return .result()
    }
}

// MARK: - Timeline

struct RituelEntry: TimelineEntry {
    let date: Date
    let today: DayInfo
    let tomorrow: DayInfo
    let streak: Int
    let nextShaveIn: Int?
    let synced: Bool
    let configured: Bool
    let shavedToday: Bool
    var state: SyncState = .ok
    var feedGen: Double = 0
    var hasCode: Bool = false
}

struct Provider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> RituelEntry { entry(for: Date(), config: RituelConfig(), remote: nil, state: .ok) }

    func snapshot(for configuration: RituelConfig, in context: Context) async -> RituelEntry {
        entry(for: Date(), config: configuration, remote: Remote.cached(), state: .ok)
    }

    func timeline(for configuration: RituelConfig, in context: Context) async -> Timeline<RituelEntry> {
        let cal = Calendar.current
        let now = Date()
        let (remote, state) = await Remote.fetch(code: configuration.code)
        var entries: [RituelEntry] = [entry(for: now, config: configuration, remote: remote, state: state)]
        var day = cal.startOfDay(for: now)
        for _ in 0..<7 {
            if let next = cal.date(byAdding: .day, value: 1, to: day) {
                day = next
                entries.append(entry(for: next, config: configuration, remote: remote, state: state))
            }
        }
        let refresh = cal.date(byAdding: .hour, value: 2, to: now) ?? now.addingTimeInterval(7200)
        return Timeline(entries: entries, policy: .after(refresh))
    }

    func entry(for date: Date, config: RituelConfig, remote: Feed?, state: SyncState) -> RituelEntry {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: date) ?? date

        if let feed = SharedStore.feed() ?? remote {
            let tk = dayKey.string(from: date), mk = dayKey.string(from: tomorrow)
            if let t = feed.days.first(where: { $0.date == tk }) {
                var shaveIn: Int? = nil
                if let s = feed.nextShave, let d = dayKey.date(from: s) {
                    let n = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: d)).day ?? -1
                    shaveIn = n >= 0 ? n : nil
                }
                let m = feed.days.first(where: { $0.date == mk }) ?? t
                return RituelEntry(date: date, today: t, tomorrow: m, streak: feed.streak,
                                   nextShaveIn: shaveIn, synced: true, configured: true, shavedToday: false, state: state,
                                   feedGen: feed.gen, hasCode: Remote.clean(config.code) != nil)
            }
        }

        var rec = Set(ShaveLog.dates)
        if let ls = config.lastShave { rec.insert(dayKey.string(from: ls)) }
        let engine = Engine(recorded: rec, interval: config.interval)
        return RituelEntry(date: date, today: engine.day(date), tomorrow: engine.day(tomorrow), streak: 0,
                           nextShaveIn: engine.nextShaveIn(from: date), synced: false,
                           configured: !rec.isEmpty, shavedToday: ShaveLog.shavedToday, state: state,
                           feedGen: 0, hasCode: Remote.clean(config.code) != nil)
    }
}

// MARK: - Style

extension Color {
    /// Pastel violet in light mode, deep violet at night (same accent as the app).
    static let rAccent = Color(UIColor { t in
        t.userInterfaceStyle == .dark
            ? UIColor(red: 0.357, green: 0.251, blue: 0.761, alpha: 1)
            : UIColor(red: 0.643, green: 0.549, blue: 0.941, alpha: 1)
    })
    static let rInk = Color(UIColor { t in
        t.userInterfaceStyle == .dark
            ? UIColor(red: 0.718, green: 0.651, blue: 1.0, alpha: 1)
            : UIColor(red: 0.478, green: 0.373, blue: 0.839, alpha: 1)
    })
}

func symbol(_ kind: String) -> String {
    switch kind {
    case "retinol": return "moon.stars.fill"
    case "argile": return "leaf.fill"
    case "shave": return "scissors"
    default: return "shield.fill"
    }
}

// MARK: - Views

struct SmallView: View {
    let e: RituelEntry
    var note: String { e.today.sub }
    var diag: String {
        let v = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        if e.synced && e.feedGen > 0 {
            let f = DateFormatter(); f.dateFormat = "HH:mm"; f.locale = Locale(identifier: "fr_FR")
            let d = Date(timeIntervalSince1970: e.feedGen / 1000)
            return "v\(v) · synchro \(f.string(from: d))" + (e.state == .ok ? "" : " · " + e.state.rawValue)
        }
        if !e.hasCode { return "v\(v) · code non saisi" }
        return "v\(v) · " + e.state.label.replacingOccurrences(of: "Synchro : ", with: "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("CE SOIR").font(.caption2.weight(.semibold)).foregroundColor(.rInk)
                Spacer(minLength: 0)
                if e.streak > 0 {
                    Image(systemName: "flame.fill").font(.caption2).foregroundColor(.rAccent)
                    Text("\(e.streak)").font(.caption2.weight(.semibold)).foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: symbol(e.today.kind))
                .font(.system(size: 26, weight: .semibold))
                .foregroundColor(.rAccent)
            Text(e.today.title)
                .font(.system(.title3, design: .rounded).weight(.bold))
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(note)
                .font(.caption2).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Text(diag)
                .font(.system(size: 9)).foregroundColor(.secondary.opacity(0.8)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct Row: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption).foregroundColor(.rAccent).frame(width: 16)
            Text(text).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}

struct MediumView: View {
    let e: RituelEntry
    var shaveText: String {
        guard let n = e.nextShaveIn else { return "Rasage : à planifier" }
        return n == 0 ? "Rasage ce soir" : n == 1 ? "Rasage demain" : "Rasage dans \(n) j"
    }
    var body: some View {
        HStack(spacing: 14) {
            SmallView(e: e)
            VStack(alignment: .leading, spacing: 7) {
                Spacer(minLength: 0)
                if e.today.aza { Row(icon: "sun.max.fill", text: "Ce matin : azélaïque") }
                Row(icon: symbol(e.tomorrow.kind), text: "Demain : \(e.tomorrow.title)")
                Row(icon: "scissors", text: shaveText)
                if let uv = e.today.uv { Row(icon: "sun.max", text: "UV max \(Int(uv.rounded()))") }
                if !e.synced {
                    Button(intent: MarkShavedIntent()) {
                        Label(e.shavedToday ? "Rasé ✓" : "Rasé ce soir", systemImage: "scissors")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(Color.rAccent.opacity(e.shavedToday ? 0.18 : 1)))
                            .foregroundColor(e.shavedToday ? .rInk : .white)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct RituelView: View {
    @Environment(\.widgetFamily) var family
    let entry: RituelEntry

    var body: some View {
        switch family {
        case .systemMedium:
            MediumView(e: entry)
                .containerBackground(for: .widget) { Color(UIColor.systemBackground) }
        case .accessoryRectangular:
            HStack(spacing: 6) {
                Image(systemName: symbol(entry.today.kind)).font(.title3)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Ce soir").font(.caption2)
                    Text(entry.today.title).font(.headline).lineLimit(1)
                    Text(entry.today.sub).font(.caption2).lineLimit(1)
                }
            }
            .containerBackground(for: .widget) { Color.clear }
        case .accessoryInline:
            Label("Ce soir : \(entry.today.title)", systemImage: symbol(entry.today.kind))
                .containerBackground(for: .widget) { Color.clear }
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: symbol(entry.today.kind)).font(.title3)
            }
            .containerBackground(for: .widget) { Color.clear }
        default:
            SmallView(e: entry)
                .containerBackground(for: .widget) { Color(UIColor.systemBackground) }
        }
    }
}

// MARK: - Widget

struct RituelWidget: Widget {
    let kind = "RituelWidget"
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: RituelConfig.self, provider: Provider()) { entry in
            RituelView(entry: entry)
        }
        .configurationDisplayName("Ce soir")
        .description("L'étape clé de ta skincare du soir : rasage, rétinol, argile ou récupération.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline, .accessoryCircular])
    }
}

@main
struct RituelWidgetBundle: WidgetBundle {
    var body: some Widget {
        RituelWidget()
    }
}
