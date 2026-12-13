import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var devinCredentialSource = "Detecting…"
    @State private var antigravityCLISource = "Detecting…"
    @State private var antigravityCLIPath = ""
    @State private var antigravityProxyURL = ""
    @State private var antigravityProxyError: String?
    @State private var antigravityPACOnly = false
    @State private var kimiWebToken = ""
    @State private var deepseekAPIKey = ""

    private var settings: AppSettings { appState.settings }

    var body: some View {
        ScrollView {
            Form {
                Section("Providers") {
                    ForEach(ProviderID.allCases) { provider in
                        HStack {
                            Toggle(provider.displayName, isOn: binding(for: provider))
                            Spacer()
                            if provider.showsInMenuBar {
                                Picker("Menu bar", selection: displayBinding(for: provider)) {
                                    ForEach(AppSettings.MenuBarDisplay.allCases) { display in
                                        Text(display.label(for: provider)).tag(display)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(width: 140)
                                .disabled(!settings.enabledProviders.contains(provider))
                            }
                        }
                    }
                    Text(#""Both" draws two stacked bars: short-period quota on top, weekly quota below. With "Icons + %" it shows the fuller window."#)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Menu bar style", selection: menuBarStyleBinding) {
                        ForEach(AppSettings.MenuBarStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    Picker("Menu bar shows", selection: primaryProviderBinding) {
                        ForEach(ProviderID.allCases.filter(\.showsInMenuBar)) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .disabled(settings.menuBarStyle == .providers)
                }

                Section("General") {
                    Picker("Refresh", selection: refreshIntervalBinding) {
                        ForEach(AppSettings.RefreshInterval.allCases) { interval in
                            Text(interval.label).tag(interval)
                        }
                    }
                    Toggle("Show remaining instead of used", isOn: showRemainingBinding)
                    Toggle("Launch at login", isOn: launchAtLoginBinding)
                    Toggle(#""Out of mana" alert when critical"#, isOn: outOfManaBinding)
                }

                Section("Kimi web session") {
                    SecureField("refresh_token", text: $kimiWebToken)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Save") {
                            let trimmed = kimiWebToken.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task {
                                if trimmed.isEmpty {
                                    await KimiWebCredentialStore.shared.clear()
                                } else {
                                    await KimiWebCredentialStore.shared.importRefreshToken(trimmed)
                                }
                                kimiWebToken = ""
                                await appState.refresh()
                            }
                        }
                        .disabled(kimiWebToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  && KeychainHelper.read(service: KeychainHelper.kimiWebService,
                                                         account: KeychainHelper.kimiWebAccount) == nil)
                        if KeychainHelper.read(service: KeychainHelper.kimiWebService,
                                               account: KeychainHelper.kimiWebAccount) != nil {
                            Label("Token saved", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        }
                    }
                    Text("Shows the real booster recharge balance. Copy from kimi.com: "
                         + "DevTools → Console → localStorage.getItem('refresh_token'). "
                         + "Valid ~90 days.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Codex") {
                    Toggle("Auto-use expiring reset credits", isOn: codexAutoUseBinding)
                    Picker("Trigger window", selection: codexAutoResetLeadTimeBinding) {
                        ForEach(AppSettings.CodexAutoResetLeadTime.allCases) { lead in
                            Text(lead.label).tag(lead)
                        }
                    }
                    .disabled(!settings.codexAutoUseExpiringReset)
                    Picker("Minimum usage", selection: codexAutoResetMinUsageBinding) {
                        ForEach(AppSettings.CodexAutoResetMinUsage.allCases) { threshold in
                            Text(threshold.label).tag(threshold)
                        }
                    }
                    .disabled(!settings.codexAutoUseExpiringReset)
                    Text("Checks fresh Codex usage right before a reset credit expires and "
                         + "spends only that expiring credit when usage meets the threshold. "
                         + "Skips automatically if nothing needs resetting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("DeepSeek") {
                    SecureField("API key", text: $deepseekAPIKey)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Save") {
                            Task {
                                await DeepSeekCredentialStore.shared.save(deepseekAPIKey)
                                deepseekAPIKey = ""
                                await appState.refresh()
                            }
                        }
                        .disabled(deepseekAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  && KeychainHelper.read(service: KeychainHelper.deepseekService,
                                                         account: KeychainHelper.deepseekAccount) == nil)
                        if KeychainHelper.read(service: KeychainHelper.deepseekService,
                                               account: KeychainHelper.deepseekAccount) != nil {
                            Label("Key saved", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        }
                    }
                    TextField("Low balance warning (¥)", value: lowBalanceThresholdBinding,
                              format: .number)
                        .textFieldStyle(.roundedBorder)
                    Text("Create a key at platform.deepseek.com → API keys. "
                         + "Stored in the Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Antigravity") {
                    LabeledContent("CLI", value: antigravityCLISource)
                    Picker("Auto-check cooldown", selection: antigravityCooldownBinding) {
                        ForEach(AppSettings.AntigravityCooldown.allCases) { cooldown in
                            Text(cooldown.label).tag(cooldown)
                        }
                    }
                    Picker("Menu bar group", selection: antigravityGroupBinding) {
                        ForEach(AppSettings.AntigravityMenuBarGroup.allCases) { group in
                            Text(group.label).tag(group)
                        }
                    }
                    TextField("CLI path (optional)", text: $antigravityCLIPath,
                              prompt: Text("/opt/homebrew/bin/agy"))
                        .textFieldStyle(.roundedBorder)
                    TextField("Proxy URL (optional)", text: $antigravityProxyURL,
                              prompt: Text("http://127.0.0.1:7890"))
                        .textFieldStyle(.roundedBorder)
                    if let proxyError = antigravityProxyError {
                        Text(proxyError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if antigravityPACOnly && settings.antigravityProxyURL.isEmpty {
                        Text("PAC system proxy detected — enter a static Proxy URL above if `agy` needs a proxy.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Button("Apply") {
                            let trimmedPath = antigravityCLIPath.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedProxy = antigravityProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let error = AntigravityProvider.validateProxyURL(trimmedProxy) {
                                antigravityProxyError = error
                                return
                            }
                            antigravityProxyError = nil
                            let changed = trimmedPath != settings.antigravityCLIPath
                                || trimmedProxy != settings.antigravityProxyURL
                            settings.antigravityCLIPath = trimmedPath
                            settings.antigravityProxyURL = trimmedProxy
                            antigravityCLIPath = trimmedPath
                            antigravityProxyURL = trimmedProxy
                            Task {
                                let (detected, pacOnly) = await Task.detached {
                                    let path = AntigravityProvider.discoverCLIPath(customPath: trimmedPath) ?? "Not found"
                                    return (path, AntigravityCLI.isPACOnlySystemProxy())
                                }.value
                                guard trimmedPath == settings.antigravityCLIPath,
                                      trimmedProxy == settings.antigravityProxyURL else { return }
                                antigravityCLISource = detected
                                antigravityPACOnly = pacOnly
                                if changed {
                                    await AntigravityUsageService.shared.invalidateForConfigChange()
                                    if settings.enabledProviders.contains(.antigravity) {
                                        await appState.refresh(trigger: .settingsApply)
                                    }
                                }
                            }
                        }
                        Spacer()
                    }
                    Text("Uses `agy usage --json` only (never runs prompt mode and never reads OAuth tokens). "
                         + "Inherits static macOS HTTP/HTTPS/SOCKS system proxies when Proxy URL is empty; "
                         + "Apply and Refresh share a 60s minimum cooldown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Devin") {
                    LabeledContent("Credential", value: devinCredentialSource)
                    Text("Detected automatically from the Devin Desktop sign-in "
                         + "or devin CLI (~/.local/share/devin/credentials.toml).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 460, height: 640)
        .task {
            antigravityCLIPath = settings.antigravityCLIPath
            antigravityProxyURL = settings.antigravityProxyURL
            let customPath = settings.antigravityCLIPath
            let customProxy = settings.antigravityProxyURL
            let (devinSource, agySource, pacOnly) = await Task.detached {
                let devin = (try? DevinProvider.discoverCredentials())?.sourceLabel ?? "Not detected"
                let agy = AntigravityProvider.discoverCLIPath(customPath: customPath) ?? "Not found"
                let pac = AntigravityCLI.isPACOnlySystemProxy()
                return (devin, agy, pac)
            }.value
            devinCredentialSource = devinSource
            if customPath == settings.antigravityCLIPath,
               customProxy == settings.antigravityProxyURL {
                antigravityCLISource = agySource
                antigravityPACOnly = pacOnly
            }
        }
    }

    // MARK: - Bindings (AppSettings is @Observable; explicit bindings keep didSet persistence)

    private func binding(for provider: ProviderID) -> Binding<Bool> {
        Binding(
            get: { settings.enabledProviders.contains(provider) },
            set: { enabled in
                if enabled { settings.enabledProviders.insert(provider) }
                else { settings.enabledProviders.remove(provider) }
                if provider == .codex {
                    appState.codexAutoResetSettingsChanged()
                }
            })
    }

    private func displayBinding(for provider: ProviderID) -> Binding<AppSettings.MenuBarDisplay> {
        Binding(
            get: { settings.menuBarDisplay(for: provider) },
            set: { settings.setMenuBarDisplay($0, for: provider) })
    }

    private var primaryProviderBinding: Binding<ProviderID> {
        Binding(
            get: { settings.primaryProvider },
            set: { settings.primaryProvider = $0 })
    }

    private var menuBarStyleBinding: Binding<AppSettings.MenuBarStyle> {
        Binding(
            get: { settings.menuBarStyle },
            set: { settings.menuBarStyle = $0 })
    }

    private var refreshIntervalBinding: Binding<AppSettings.RefreshInterval> {
        Binding(
            get: { settings.refreshInterval },
            set: {
                settings.refreshInterval = $0
                appState.restartCadence()
            })
    }

    private var showRemainingBinding: Binding<Bool> {
        Binding(
            get: { settings.showRemaining },
            set: { settings.showRemaining = $0 })
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { settings.launchAtLogin },
            set: { newValue in
                do {
                    if newValue { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                    settings.launchAtLogin = newValue
                } catch {
                    settings.launchAtLogin = SMAppService.mainApp.status == .enabled
                }
            })
    }

    private var outOfManaBinding: Binding<Bool> {
        Binding(
            get: { settings.outOfManaAlert },
            set: { settings.outOfManaAlert = $0 })
    }

    private var lowBalanceThresholdBinding: Binding<Double> {
        Binding(
            get: { settings.lowBalanceThreshold },
            set: { settings.lowBalanceThreshold = $0 })
    }

    private var antigravityCooldownBinding: Binding<AppSettings.AntigravityCooldown> {
        Binding(
            get: { settings.antigravityCooldown },
            set: { settings.antigravityCooldown = $0 })
    }

    private var antigravityGroupBinding: Binding<AppSettings.AntigravityMenuBarGroup> {
        Binding(
            get: { settings.antigravityMenuBarGroup },
            set: { settings.antigravityMenuBarGroup = $0 })
    }

    private var codexAutoUseBinding: Binding<Bool> {
        Binding(
            get: { settings.codexAutoUseExpiringReset },
            set: {
                settings.codexAutoUseExpiringReset = $0
                appState.codexAutoResetSettingsChanged()
            })
    }

    private var codexAutoResetLeadTimeBinding: Binding<AppSettings.CodexAutoResetLeadTime> {
        Binding(
            get: { settings.codexAutoResetLeadTime },
            set: {
                settings.codexAutoResetLeadTime = $0
                appState.codexAutoResetSettingsChanged()
            })
    }

    private var codexAutoResetMinUsageBinding: Binding<AppSettings.CodexAutoResetMinUsage> {
        Binding(
            get: { settings.codexAutoResetMinUsage },
            set: {
                settings.codexAutoResetMinUsage = $0
                appState.codexAutoResetSettingsChanged()
            })
    }
}
