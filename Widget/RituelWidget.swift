import WidgetKit
import SwiftUI
import Security

// MARK: - Data shared by the app (App Group "group.com.mihol.rituel")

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

enum SharedStore {
    static var groupID: String {
        if let alt = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String], let first = alt.first {
            return first
        }
        return "group.com.mihol.rituel"
    }

    /// Bundle id of the host app (widget id minus its last component).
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
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "rituel",
                                kSecAttrAccount as String: "widget",
                                kSecAttrAccessGroup as String: "\(p).\(appBundleID)",
                                kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Feed.self, from: d)
    }

    static func feed() -> Feed? { fromGroup() ?? fromKeychain() }
}

let dayKey: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

/// Fallback when the app has not shared its plan yet (no shave dates known).
func templateDay(_ date: Date) -> DayInfo {
    let wd = (Calendar.current.component(.weekday, from: date) + 5) % 7 // 0 = Monday
    let k = dayKey.string(from: date)
    switch wd {
    case 0, 5:
        return DayInfo(date: k, kind: "retinol", title: "Rétinol", sub: "20 min après la douche", aza: false, uv: nil)
    case 2:
        return DayInfo(date: k, kind: "argile", title: "Masque argile", sub: "5–10 min, rincer avant séchage", aza: false, uv: nil)
    case 1, 4:
        return DayInfo(date: k, kind: "rest", title: "Récupération", sub: "Avène généreuse, sans actif", aza: true, uv: nil)
    default:
        return DayInfo(date: k, kind: "rest", title: "Récupération", sub: "Avène généreuse, sans actif", aza: false, uv: nil)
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
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> RituelEntry { entry(for: Date()) }

    func getSnapshot(in context: Context, completion: @escaping (RituelEntry) -> Void) {
        completion(entry(for: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RituelEntry>) -> Void) {
        let cal = Calendar.current
        let now = Date()
        var entries: [RituelEntry] = [entry(for: now)]
        var day = cal.startOfDay(for: now)
        for _ in 0..<7 {
            if let next = cal.date(byAdding: .day, value: 1, to: day) {
                day = next
                entries.append(entry(for: next))
            }
        }
        let refresh = cal.date(byAdding: .hour, value: 2, to: now) ?? now.addingTimeInterval(7200)
        completion(Timeline(entries: entries, policy: .after(refresh)))
    }

    func entry(for date: Date) -> RituelEntry {
        let cal = Calendar.current
        let feed = SharedStore.feed()
        func info(_ d: Date) -> DayInfo {
            let k = dayKey.string(from: d)
            return feed?.days.first(where: { $0.date == k }) ?? templateDay(d)
        }
        let tomorrow = cal.date(byAdding: .day, value: 1, to: date) ?? date
        var shaveIn: Int? = nil
        if let s = feed?.nextShave, let d = dayKey.date(from: s) {
            let n = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: d)).day ?? -1
            shaveIn = n >= 0 ? n : nil
        }
        return RituelEntry(date: date, today: info(date), tomorrow: info(tomorrow),
                           streak: feed?.streak ?? 0, nextShaveIn: shaveIn, synced: feed != nil)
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

extension View {
    @ViewBuilder func widgetBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            self.containerBackground(for: .widget) { Color(UIColor.systemBackground) }
        } else {
            self.padding().background(Color(UIColor.systemBackground))
        }
    }
}

// MARK: - Views

struct SmallView: View {
    let e: RituelEntry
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
            Text(e.synced ? e.today.sub : "Programme type · ouvre l'app")
                .font(.caption2).foregroundColor(.secondary).lineLimit(2)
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
            VStack(alignment: .leading, spacing: 8) {
                Spacer(minLength: 0)
                if e.today.aza { Row(icon: "sun.max.fill", text: "Ce matin : azélaïque") }
                Row(icon: symbol(e.tomorrow.kind), text: "Demain : \(e.tomorrow.title)")
                Row(icon: "scissors", text: shaveText)
                if let uv = e.today.uv { Row(icon: "sun.max", text: "UV max \(Int(uv.rounded()))") }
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
            MediumView(e: entry).widgetBackground()
        case .accessoryRectangular:
            HStack(spacing: 6) {
                Image(systemName: symbol(entry.today.kind)).font(.title3)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Ce soir").font(.caption2)
                    Text(entry.today.title).font(.headline).lineLimit(1)
                    Text(entry.today.sub).font(.caption2).lineLimit(1)
                }
            }
            .widgetAccessoryBackground()
        case .accessoryInline:
            Label("Ce soir : \(entry.today.title)", systemImage: symbol(entry.today.kind))
                .widgetAccessoryBackground()
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: symbol(entry.today.kind)).font(.title3)
            }
            .widgetAccessoryBackground()
        default:
            SmallView(e: entry).widgetBackground()
        }
    }
}

extension View {
    @ViewBuilder func widgetAccessoryBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            self.containerBackground(for: .widget) { Color.clear }
        } else {
            self
        }
    }
}

// MARK: - Widget

struct RituelWidget: Widget {
    let kind = "RituelWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: Provider()) { entry in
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
