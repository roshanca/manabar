import Foundation

/// User-facing preferences, persisted in UserDefaults. (Named AppSettings to
/// avoid colliding with SwiftUI's `Settings` scene.)
@MainActor @Observable
final class AppSettings {
    static let shared = AppSettings()

    enum RefreshInterval: Int, CaseIterable, Identifiable, Sendable {
        case manual = 0
        case oneMinute = 60
        case fiveMinutes = 300
        case fifteenMinutes = 900
        case thirtyMinutes = 1800
        case oneHour = 3600

        var id: Int { rawValue }
        var seconds: TimeInterval { TimeInterval(rawValue) }

        var label: String {
            switch self {
            case .manual: "Manual"
            case .oneMinute: "Every minute"
            case .fiveMinutes: "Every 5 minutes"
            case .fifteenMinutes: "Every 15 minutes"
            case .thirtyMinutes: "Every 30 minutes"
            case .oneHour: "Every hour"
            }
        }
    }

    /// Menu-bar presentation: the mana bar for the primary provider, or an
    /// icon + percentage slot for every enabled provider.
    enum MenuBarStyle: String, CaseIterable, Identifiable, Sendable {
        case manaBar
        case providers

        var id: String { rawValue }

        var label: String {
            switch self {
            case .manaBar: "Mana bar"
            case .providers: "Icons + %"
            }
        }
    }

    /// How a provider's quota appears in the menu bar: one window, or both
    /// stacked (short-period on top, weekly below). Raw values stay
    /// compatible with the MetricKind strings persisted by older builds —
    /// this is a display mode, not a quota window, so MetricKind stays
    /// session/weekly only.
    enum MenuBarDisplay: String, CaseIterable, Identifiable, Sendable {
        case session
        case weekly
        case dual

        var id: String { rawValue }

        /// Per-provider option label — Devin's short window is daily, not 5h.
        func label(for provider: ProviderID) -> String {
            switch self {
            case .session: provider == .devin ? "Daily / session" : "5h / session"
            case .weekly: "Weekly"
            case .dual: "Both"
            }
        }
    }

    /// Minimum interval between automatic `agy usage --json` invocations.
    /// Deliberately conservative: Antigravity checks spawn a local CLI process.
    enum AntigravityCooldown: Int, CaseIterable, Identifiable, Sendable {
        case fifteenMinutes = 900
        case thirtyMinutes = 1800
        case oneHour = 3600
        case manualOnly = 0

        var id: Int { rawValue }
        var seconds: TimeInterval { TimeInterval(rawValue) }

        var label: String {
            switch self {
            case .fifteenMinutes: "Every 15 minutes"
            case .thirtyMinutes: "Every 30 minutes"
            case .oneHour: "Every hour"
            case .manualOnly: "Manual refresh only"
            }
        }
    }

    /// Which Antigravity model group drives the menu-bar gauge when multiple
    /// groups (Gemini, Claude & GPT) share the same 5h/weekly window.
    enum AntigravityMenuBarGroup: String, CaseIterable, Identifiable, Sendable {
        case mostUsed
        case gemini
        case claudeGPT

        var id: String { rawValue }

        var label: String {
            switch self {
            case .mostUsed: "Most used"
            case .gemini: "Gemini"
            case .claudeGPT: "Claude & GPT"
            }
        }
    }

    /// How far ahead of a Codex reset credit's expiry ManaBar checks usage
    /// and automatically spends the expiring credit.
    enum CodexAutoResetLeadTime: Int, CaseIterable, Identifiable, Sendable {
        case twoMinutes = 120
        case threeMinutes = 180
        case fiveMinutes = 300
        case tenMinutes = 600

        var id: Int { rawValue }
        var seconds: TimeInterval { TimeInterval(rawValue) }

        var label: String {
            switch self {
            case .twoMinutes: "2 minutes before"
            case .threeMinutes: "3 minutes before"
            case .fiveMinutes: "5 minutes before"
            case .tenMinutes: "10 minutes before"
            }
        }

        var shortLabel: String {
            "\(rawValue / 60)m"
        }
    }

    /// Minimum peak window usage required before auto-using an expiring Codex
    /// reset credit.
    enum CodexAutoResetMinUsage: Int, CaseIterable, Identifiable, Sendable {
        case any = 0
        case tenPercent = 10
        case twentyFivePercent = 25
        case fiftyPercent = 50

        var id: Int { rawValue }

        var label: String {
            switch self {
            case .any: "Any usage (> 0%)"
            case .tenPercent: "≥ 10% used"
            case .twentyFivePercent: "≥ 25% used"
            case .fiftyPercent: "≥ 50% used"
            }
        }

        var shortLabel: String {
            switch self {
            case .any: "> 0%"
            case .tenPercent: "≥ 10%"
            case .twentyFivePercent: "≥ 25%"
            case .fiftyPercent: "≥ 50%"
            }
        }
    }

    private let defaults = UserDefaults.standard

    var enabledProviders: Set<ProviderID> {
        didSet { defaults.set(enabledProviders.map(\.rawValue).sorted(), forKey: "enabledProviders") }
    }
    /// The provider whose quota drives the menu-bar mana bar.
    var primaryProvider: ProviderID {
        didSet { defaults.set(primaryProvider.rawValue, forKey: "primaryProvider") }
    }
    /// Mana bar vs. per-provider icon+% strip.
    var menuBarStyle: MenuBarStyle {
        didSet { defaults.set(menuBarStyle.rawValue, forKey: "menuBarStyle") }
    }
    /// Which display mode (session/weekly/dual) each provider uses in the
    /// menu bar when primary.
    var menuBarMetric: [ProviderID: MenuBarDisplay] {
        didSet {
            let encoded = Dictionary(uniqueKeysWithValues: menuBarMetric.map { ($0.key.rawValue, $0.value.rawValue) })
            defaults.set(encoded, forKey: "menuBarMetric")
        }
    }
    var refreshInterval: RefreshInterval {
        didSet { defaults.set(refreshInterval.rawValue, forKey: "refreshInterval") }
    }
    /// true → show "77 left", false → show "23% used".
    var showRemaining: Bool {
        didSet { defaults.set(showRemaining, forKey: "showRemaining") }
    }
    var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: "launchAtLogin") }
    }
    /// Easter egg: show an "Out of mana" label when the bar is critical.
    var outOfManaAlert: Bool {
        didSet { defaults.set(outOfManaAlert, forKey: "outOfManaAlert") }
    }
    /// Wallet-balance warning level (DeepSeek): totals below this turn
    /// orange in the popover. Currency-agnostic — compared against the
    /// raw balance number.
    var lowBalanceThreshold: Double {
        didSet { defaults.set(lowBalanceThreshold, forKey: "lowBalanceThreshold") }
    }
    var antigravityCooldown: AntigravityCooldown {
        didSet { defaults.set(antigravityCooldown.rawValue, forKey: "antigravityCooldown") }
    }
    var antigravityMenuBarGroup: AntigravityMenuBarGroup {
        didSet { defaults.set(antigravityMenuBarGroup.rawValue, forKey: "antigravityMenuBarGroup") }
    }
    /// Optional explicit path to the `agy` executable (empty = auto-detect).
    var antigravityCLIPath: String {
        didSet { defaults.set(antigravityCLIPath, forKey: "antigravityCLIPath") }
    }
    /// Optional proxy URL override for `agy usage --json` (empty = use macOS system proxy).
    var antigravityProxyURL: String {
        didSet { defaults.set(antigravityProxyURL, forKey: "antigravityProxyURL") }
    }
    /// Automatically evaluate and spend an expiring Codex reset credit shortly before expiry.
    var codexAutoUseExpiringReset: Bool {
        didSet { defaults.set(codexAutoUseExpiringReset, forKey: "codexAutoUseExpiringReset") }
    }
    var codexAutoResetLeadTime: CodexAutoResetLeadTime {
        didSet { defaults.set(codexAutoResetLeadTime.rawValue, forKey: "codexAutoResetLeadTime") }
    }
    var codexAutoResetMinUsage: CodexAutoResetMinUsage {
        didSet { defaults.set(codexAutoResetMinUsage.rawValue, forKey: "codexAutoResetMinUsage") }
    }

    private init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.stringArray(forKey: "enabledProviders") {
            enabledProviders = Set(raw.compactMap(ProviderID.init(rawValue:)))
        } else {
            // Popover-only (DeepSeek) and CLI-backed (Antigravity) providers are opt-in.
            enabledProviders = Set(ProviderID.allCases.filter { $0 != .deepseek && $0 != .antigravity })
        }
        if let raw = defaults.string(forKey: "primaryProvider"),
           let provider = ProviderID(rawValue: raw),
           provider.showsInMenuBar {
            primaryProvider = provider
        } else {
            primaryProvider = .kimi
        }
        menuBarStyle = defaults.string(forKey: "menuBarStyle")
            .flatMap(MenuBarStyle.init(rawValue:)) ?? .manaBar
        menuBarMetric = (defaults.dictionary(forKey: "menuBarMetric") as? [String: String])?
            .reduce(into: [:]) { result, pair in
                guard let provider = ProviderID(rawValue: pair.key),
                      let kind = MenuBarDisplay(rawValue: pair.value) else { return }
                result[provider] = kind
            } ?? [:]
        if let rawInterval = defaults.object(forKey: "refreshInterval") as? Int,
           let interval = RefreshInterval(rawValue: rawInterval) {
            refreshInterval = interval
        } else {
            // NB: defaults.integer(forKey:) returns 0 for missing keys, and
            // rawValue 0 means .manual — never read this key via integer(forKey:).
            refreshInterval = .fiveMinutes
        }
        showRemaining = defaults.object(forKey: "showRemaining") as? Bool ?? false
        launchAtLogin = defaults.bool(forKey: "launchAtLogin")
        outOfManaAlert = defaults.object(forKey: "outOfManaAlert") as? Bool ?? true
        lowBalanceThreshold = defaults.object(forKey: "lowBalanceThreshold") as? Double ?? 10
        if let rawCooldown = defaults.object(forKey: "antigravityCooldown") as? Int,
           let cooldown = AntigravityCooldown(rawValue: rawCooldown) {
            antigravityCooldown = cooldown
        } else {
            // NB: 0 means .manualOnly — never read via defaults.integer(forKey:).
            antigravityCooldown = .fifteenMinutes
        }
        antigravityMenuBarGroup = defaults.string(forKey: "antigravityMenuBarGroup")
            .flatMap(AntigravityMenuBarGroup.init(rawValue:)) ?? .mostUsed
        antigravityCLIPath = defaults.string(forKey: "antigravityCLIPath") ?? ""
        antigravityProxyURL = defaults.string(forKey: "antigravityProxyURL") ?? ""
        codexAutoUseExpiringReset = defaults.bool(forKey: "codexAutoUseExpiringReset")
        if let rawLead = defaults.object(forKey: "codexAutoResetLeadTime") as? Int,
           let lead = CodexAutoResetLeadTime(rawValue: rawLead) {
            codexAutoResetLeadTime = lead
        } else {
            codexAutoResetLeadTime = .threeMinutes
        }
        if let rawMinUsage = defaults.object(forKey: "codexAutoResetMinUsage") as? Int,
           let minUsage = CodexAutoResetMinUsage(rawValue: rawMinUsage) {
            codexAutoResetMinUsage = minUsage
        } else {
            // NB: 0 means .any — never read via defaults.integer(forKey:).
            codexAutoResetMinUsage = .any
        }
    }

    /// Unknown or missing persisted values fall back per provider to
    /// `.session` without resetting other valid settings.
    func menuBarDisplay(for provider: ProviderID) -> MenuBarDisplay {
        menuBarMetric[provider] ?? .session
    }

    func setMenuBarDisplay(_ display: MenuBarDisplay, for provider: ProviderID) {
        menuBarMetric[provider] = display
    }
}
