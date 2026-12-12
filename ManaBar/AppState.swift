import Foundation
import OSLog

private let logger = Logger(subsystem: "com.roshan.manabar", category: "refresh")

/// Global app state: latest snapshot per provider, refresh cadence, staleness.
/// Zero CPU between refreshes — the cadence is a sleeping Task.
@MainActor @Observable
final class AppState {
    let settings = AppSettings.shared

    private(set) var snapshots: [ProviderID: ProviderSnapshot] = [:]
    /// Per-provider failure messages; a provider with a failure keeps its last
    /// good snapshot and renders stale.
    private(set) var failures: [ProviderID: String] = [:]
    private(set) var lastRefresh: Date?
    private(set) var isRefreshing = false

    private var cadenceTask: Task<Void, Never>?
    private var pendingSettingsApply = false
    private var antigravityRetryTask: Task<Void, Never>?
    private var antigravityRetryID: UUID?

    func startCadence() {
        guard cadenceTask == nil else { return }
        cadenceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let interval = self?.settings.refreshInterval.seconds ?? 0
                guard interval > 0 else { return } // manual mode: refresh once, then idle
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Call after the refresh interval changes so the new cadence takes effect.
    func restartCadence() {
        cadenceTask?.cancel()
        cadenceTask = nil
        startCadence()
    }

    func refresh(trigger: RefreshTrigger = .automatic) async {
        if isRefreshing {
            if trigger == .settingsApply {
                pendingSettingsApply = true
            }
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefresh = Date()
        }

        var currentTrigger: RefreshTrigger? = trigger
        while let activeTrigger = currentTrigger {
            pendingSettingsApply = false
            if activeTrigger == .settingsApply {
                antigravityRetryTask?.cancel()
                antigravityRetryTask = nil
                antigravityRetryID = nil
            }

            let enabled = settings.enabledProviders
            let providers: [any UsageProvider]
            if activeTrigger == .settingsApply {
                providers = enabled.contains(.antigravity) ? [AntigravityProvider()] : []
            } else {
                providers = [
                    KimiProvider(), ClaudeCodeProvider(), CodexProvider(), AntigravityProvider(),
                    DevinProvider(), DeepSeekProvider(),
                ].filter { enabled.contains($0.id) }
            }

            await withTaskGroup(of: (ProviderID, ProviderSnapshot?, String?).self) { group in
                for provider in providers {
                    group.addTask {
                        do {
                            let snapshot = try await provider.fetchUsage(trigger: activeTrigger)
                            return (provider.id, snapshot, nil)
                        } catch is CancellationError {
                            // Cancellation is not a refresh failure — keep prior state intact.
                            return (provider.id, nil, nil)
                        } catch {
                            let message = (error as? ProviderFailure)?.userMessage
                                ?? "\(provider.id.displayName) could not be refreshed."
                            return (provider.id, nil, message)
                        }
                    }
                }
                for await (id, snapshot, failure) in group {
                    if let snapshot {
                        snapshots[id] = snapshot
                        failures[id] = nil
                        logger.info("\(id.rawValue): ok, \(snapshot.metrics.count) metrics")
                    } else if let failure {
                        failures[id] = failure
                        // Failure messages are provider-sanitized; never log raw errors (may contain credentials).
                        logger.error("\(id.rawValue): \(failure, privacy: .public)")
                    }
                }
            }

            // If Settings Apply was deferred by the 60s hard floor after a
            // recent subprocess, schedule one follow-up probe right when the
            // floor expires so the new config takes effect automatically.
            if activeTrigger == .settingsApply,
               !pendingSettingsApply,
               settings.enabledProviders.contains(.antigravity),
               let delay = await AntigravityUsageService.shared.pendingConfigVerificationDelay() {
                antigravityRetryTask?.cancel()
                let retryID = UUID()
                antigravityRetryID = retryID
                antigravityRetryTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay + 1))
                    guard !Task.isCancelled, let self,
                          self.antigravityRetryID == retryID,
                          self.settings.enabledProviders.contains(.antigravity) else { return }
                    // Clear our handle before calling refresh(.settingsApply) so
                    // refresh() does not cancel the currently executing retry task.
                    self.antigravityRetryTask = nil
                    self.antigravityRetryID = nil
                    await self.refresh(trigger: .settingsApply)
                }
            }

            currentTrigger = pendingSettingsApply ? .settingsApply : nil
        }
    }

    // MARK: - Codex limit resets

    /// Spends one Codex rate-limit reset credit. `redeemRequestID` is the
    /// view's idempotency key — retries reuse it so a lost answer can't
    /// double-spend. Every definitive outcome refreshes right away so the
    /// meters and the reset count drop in place.
    func claimCodexReset(redeemRequestID: String) async -> CodexResetClaimService.Outcome {
        let outcome = await CodexResetClaimService.shared.claim(redeemRequestID: redeemRequestID)
        switch outcome {
        case .success, .nothingToReset, .noCredit:
            await refresh()
        case .authExpired, .failed:
            break
        }
        return outcome
    }

    // MARK: - Menu bar state

    /// Bar slots the mana bar draws for the primary provider, top → bottom.
    /// Single-window modes keep the existing fallback to the first metric
    /// when the configured window is absent; `.dual` resolves the session
    /// and weekly windows independently — a missing window stays nil so its
    /// track position never shifts and it never counts toward the alert.
    var menuBarBars: [MenuBarBar] {
        let provider = settings.primaryProvider
        let display = settings.menuBarDisplay(for: provider)
        let metrics = filteredMetrics(for: provider, in: snapshots[provider]?.metrics ?? [])
        switch display {
        case .session, .weekly:
            let wanted: MetricKind = display == .session ? .session : .weekly
            let metric = selectMetric(for: provider, kind: wanted, in: metrics)
                ?? fallbackMetric(for: provider, in: metrics)
            return [MenuBarBar(kind: metric?.kind ?? wanted, metric: metric)]
        case .dual:
            return [
                MenuBarBar(kind: .session,
                           metric: selectMetric(for: provider, kind: .session, in: metrics)),
                MenuBarBar(kind: .weekly,
                           metric: selectMetric(for: provider, kind: .weekly, in: metrics)),
            ]
        }
    }

    /// Icon+% strip entries for the `.providers` menu-bar style — one slot
    /// per enabled provider in stable ProviderID order. `.dual` resolves to
    /// the fuller of the provider's windowed metrics; nil keeps a "--" slot
    /// so positions never shift. Popover-only providers (no menu-bar
    /// representation) never get a slot.
    var menuBarProviderEntries: [(provider: ProviderID, metric: QuotaMetric?)] {
        ProviderID.allCases
            .filter(\.showsInMenuBar)
            .filter { settings.enabledProviders.contains($0) }
            .map { provider in
                let metrics = filteredMetrics(for: provider, in: snapshots[provider]?.metrics ?? [])
                let metric = switch settings.menuBarDisplay(for: provider) {
                case .session:
                    selectMetric(for: provider, kind: .session, in: metrics)
                        ?? fallbackMetric(for: provider, in: metrics)
                case .weekly:
                    selectMetric(for: provider, kind: .weekly, in: metrics)
                        ?? fallbackMetric(for: provider, in: metrics)
                case .dual:
                    metrics.filter { $0.kind != nil }
                        .max { $0.usedRatio < $1.usedRatio }
                        ?? fallbackMetric(for: provider, in: metrics)
                }
                return (provider, metric)
            }
    }

    /// Restricts Antigravity metrics to the user's pinned model group before
    /// selecting a window, so a missing group renders an empty slot instead of
    /// silently displaying another group's quota.
    private func filteredMetrics(for provider: ProviderID,
                                 in metrics: [QuotaMetric]) -> [QuotaMetric] {
        guard provider == .antigravity else { return metrics }
        switch settings.antigravityMenuBarGroup {
        case .mostUsed:
            return metrics
        case .gemini:
            return metrics.filter { $0.group == AntigravityUsageParser.geminiGroupID }
        case .claudeGPT:
            return metrics.filter { $0.group == AntigravityUsageParser.claudeGPTGroupID }
        }
    }

    /// Selects the representative metric for a given window from already-filtered metrics.
    private func selectMetric(for provider: ProviderID, kind: MetricKind,
                              in metrics: [QuotaMetric]) -> QuotaMetric? {
        let matching = metrics.filter { $0.kind == kind }
        guard provider == .antigravity, matching.count > 1 else {
            return matching.first
        }
        return matching.max { $0.usedRatio < $1.usedRatio }
    }

    /// Fallback when the configured single window is absent. For Antigravity in
    /// `Most used` mode, pick the fullest remaining metric instead of defaulting
    /// to Gemini first.
    private func fallbackMetric(for provider: ProviderID,
                                in metrics: [QuotaMetric]) -> QuotaMetric? {
        if provider == .antigravity, settings.antigravityMenuBarGroup == .mostUsed {
            return metrics.max { $0.usedRatio < $1.usedRatio }
        }
        return metrics.first
    }

    func isStale(_ provider: ProviderID) -> Bool {
        failures[provider] != nil
    }

    func failureMessage(_ provider: ProviderID) -> String? {
        failures[provider]
    }
}
