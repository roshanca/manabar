import AppKit
import Foundation
import OSLog

private let logger = Logger(subsystem: "com.roshan.manabar", category: "refresh")

/// Owns NotificationCenter block-observer tokens and removes them deterministically
/// on deallocation without needing `@MainActor` access inside `deinit`.
private final class SystemObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(NotificationCenter, NSObjectProtocol)] = []

    func add(_ token: NSObjectProtocol, to center: NotificationCenter) {
        lock.lock()
        entries.append((center, token))
        lock.unlock()
    }

    deinit {
        lock.lock()
        let copy = entries
        entries.removeAll()
        lock.unlock()
        for (center, token) in copy {
            center.removeObserver(token)
        }
    }
}

/// User-visible outcome of an automatic pre-expiry Codex reset evaluation.
struct CodexAutoResetNotice: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case claimed
        case skipped
        case failed
    }

    let kind: Kind
    let message: String
    let timestamp: Date
}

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
    private(set) var isAutoClaimingCodexReset = false
    private(set) var codexAutoResetNotice: CodexAutoResetNotice?

    private var cadenceTask: Task<Void, Never>?
    private var pendingSettingsApply = false
    private var antigravityRetryTask: Task<Void, Never>?
    private var antigravityRetryID: UUID?

    private var isClaimingCodexReset = false
    private var codexAutoResetTask: Task<Void, Never>?
    private var codexAutoResetScheduleID: UUID?
    private var codexAutoResetAuthGeneration: UInt64 = 0
    private var codexAutoResetStates: [String: CodexAutoResetCreditState] = [:]
    /// Last confirmed credit inventory — preserved when a partial refresh gets
    /// `detailsLoaded == false` so scheduling and retries stay intact.
    private var lastKnownCodexResetItems: [ResetCredits.Item] = []
    /// Ambiguous consume POST awaiting idempotent reconciliation, tracked
    /// independently of available credit inventory.
    private var codexPendingReconciliation: CodexPendingReconciliation?
    private let systemObservers = SystemObserverBag()
    private var systemObserversInstalled = false

    func startCadence() {
        installSystemObserversIfNeeded()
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

    private func installSystemObserversIfNeeded() {
        guard !systemObserversInstalled else { return }
        systemObserversInstalled = true
        let wakeCenter = NSWorkspace.shared.notificationCenter
        let wakeToken = wakeCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleCodexAutoReset()
            }
        }
        systemObservers.add(wakeToken, to: wakeCenter)

        let clockCenter = NotificationCenter.default
        let clockToken = clockCenter.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleCodexAutoReset()
            }
        }
        systemObservers.add(clockToken, to: clockCenter)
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
                        if id == .codex {
                            applyCodexSnapshotMetadata(snapshot)
                            scheduleCodexAutoReset()
                        }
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

    /// Spends one Codex rate-limit reset credit. When `creditID` is provided,
    /// only that specific credit may be spent (preventing a stale confirmation
    /// from spending a different credit if the original one vanished).
    /// `redeemRequestID` is the view's idempotency key — retries reuse it so a
    /// lost answer can't double-spend.
    func claimCodexReset(
        creditID: String? = nil,
        redeemRequestID: String
    ) async -> CodexResetClaimService.Outcome {
        guard !isClaimingCodexReset else {
            return .failed("Another Codex reset claim is already in progress.")
        }
        cancelCodexAutoResetTask()
        isClaimingCodexReset = true
        defer {
            isClaimingCodexReset = false
            scheduleCodexAutoReset()
        }

        let outcome = await CodexResetClaimService.shared.claim(
            creditID: creditID,
            redeemRequestID: redeemRequestID
        )
        switch outcome {
        case .success, .nothingToReset, .noCredit:
            await refreshCodexSnapshot()
            await refresh()
        case .authExpired, .cancelled, .failed:
            break
        }
        return outcome
    }

    func dismissCodexAutoResetNotice() {
        codexAutoResetNotice = nil
    }

    /// Re-evaluates scheduling after any Codex auto-use setting or enabled-provider change.
    func codexAutoResetSettingsChanged() {
        codexAutoResetAuthGeneration &+= 1
        // Allow previously skipped/deferred/retry credits to be reconsidered
        // under the updated threshold or lead time. Pending reconciliation of
        // an already-sent POST stays tracked independently.
        codexAutoResetStates.removeAll()
        scheduleCodexAutoReset()
    }

    /// Schedules a single zero-CPU wakeup for the earliest expiring Codex reset
    /// credit (or an active ambiguous-POST reconciliation) so auto-use fires on
    /// time regardless of the refresh interval.
    func scheduleCodexAutoReset() {
        cancelCodexAutoResetTask()

        guard !isClaimingCodexReset else { return }

        let autoUseEnabled = settings.codexAutoUseExpiringReset
            && settings.enabledProviders.contains(.codex)
        let now = Date()
        guard let targetDate = CodexAutoResetPolicy.nextCheckDate(
            items: lastKnownCodexResetItems,
            leadTime: settings.codexAutoResetLeadTime.seconds,
            creditStates: codexAutoResetStates,
            pendingReconciliation: codexPendingReconciliation,
            autoUseEnabled: autoUseEnabled,
            now: now
        ) else {
            return
        }

        let scheduleID = UUID()
        codexAutoResetScheduleID = scheduleID
        let delay = max(targetDate.timeIntervalSince(now), 0)

        codexAutoResetTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, let self,
                  self.codexAutoResetScheduleID == scheduleID else { return }
            // Clear our handle before running so rescheduling at completion
            // does not cancel the currently executing task.
            self.codexAutoResetTask = nil
            self.codexAutoResetScheduleID = nil
            await self.runCodexAutoResetCheck()
        }
    }

    private func cancelCodexAutoResetTask() {
        codexAutoResetTask?.cancel()
        codexAutoResetTask = nil
        codexAutoResetScheduleID = nil
    }

    /// Directly refreshes only Codex usage so auto-reset never gets dropped by
    /// an unrelated in-flight full refresh or triggers other providers.
    @discardableResult
    private func refreshCodexSnapshot() async -> ProviderSnapshot? {
        do {
            let snapshot = try await CodexProvider().fetchUsage()
            snapshots[.codex] = snapshot
            failures[.codex] = nil
            applyCodexSnapshotMetadata(snapshot)
            return snapshot
        } catch is CancellationError {
            return nil
        } catch {
            let message = (error as? ProviderFailure)?.userMessage
                ?? "Codex could not be refreshed."
            failures[.codex] = message
            logger.error("codex auto-reset refresh failed: \(message, privacy: .public)")
            return nil
        }
    }

    /// Updates last-known inventory and prunes credit states ONLY when the
    /// snapshot carries a confirmed credit inventory (`resetInventoryConfirmed`).
    /// Omitted fields or partial detail failures preserve prior inventory and
    /// retry state.
    private func applyCodexSnapshotMetadata(_ snapshot: ProviderSnapshot) {
        guard snapshot.resetInventoryConfirmed else { return }
        lastKnownCodexResetItems = snapshot.resets?.items ?? []

        let activeIDs = Set(lastKnownCodexResetItems.map(\.id))
        for (creditID, state) in codexAutoResetStates {
            if !activeIDs.contains(creditID) {
                codexAutoResetStates[creditID] = nil
            } else if case .awaitingFetchRetry = state {
                // Confirmed snapshot arrived — clear fetch-failure backoff so
                // due credits evaluate right away.
                codexAutoResetStates[creditID] = nil
            }
        }
    }

    private func runCodexAutoResetCheck() async {
        guard !isClaimingCodexReset else { return }

        let now = Date()
        if let pending = codexPendingReconciliation {
            // Never start an ordinary claim while an ambiguous POST awaits
            // reconciliation; wait until `pending.retryAt` is due.
            guard now.addingTimeInterval(CodexAutoResetPolicy.timerJitterTolerance) >= pending.retryAt else {
                scheduleCodexAutoReset()
                return
            }
            isClaimingCodexReset = true
            isAutoClaimingCodexReset = true
            defer {
                isClaimingCodexReset = false
                isAutoClaimingCodexReset = false
                scheduleCodexAutoReset()
            }
            await runPendingReconciliation(pending)
            return
        }

        let autoUseEnabled = settings.codexAutoUseExpiringReset
            && settings.enabledProviders.contains(.codex)
        guard autoUseEnabled else { return }

        isClaimingCodexReset = true
        isAutoClaimingCodexReset = true
        defer {
            isClaimingCodexReset = false
            isAutoClaimingCodexReset = false
            scheduleCodexAutoReset()
        }

        // Always verify live usage and confirmed credit list right before spending.
        let freshSnapshot = await refreshCodexSnapshot()
        guard let freshSnapshot, freshSnapshot.resetInventoryConfirmed else {
            let failureNow = Date()
            let result = CodexAutoResetPolicy.recordFetchFailure(
                items: lastKnownCodexResetItems,
                leadTime: settings.codexAutoResetLeadTime.seconds,
                creditStates: codexAutoResetStates,
                now: failureNow
            )
            codexAutoResetStates = result.updatedStates
            if !result.exhaustedCreditIDs.isEmpty {
                codexAutoResetNotice = CodexAutoResetNotice(
                    kind: .failed,
                    message: "Auto-use couldn't verify Codex reset credits before expiry.",
                    timestamp: failureNow
                )
            }
            return
        }

        let authGeneration = codexAutoResetAuthGeneration
        guard settings.codexAutoUseExpiringReset,
              settings.enabledProviders.contains(.codex) else {
            return
        }

        let evalNow = Date()
        let leadTime = settings.codexAutoResetLeadTime.seconds
        let decision = CodexAutoResetPolicy.evaluate(
            snapshot: freshSnapshot,
            leadTime: leadTime,
            minUsagePercent: settings.codexAutoResetMinUsage.rawValue,
            creditStates: codexAutoResetStates,
            pendingReconciliation: codexPendingReconciliation,
            now: evalNow
        )

        switch decision {
        case .none:
            return

        case .deferForFinalCheck(let item, let retryAt, let reason):
            codexAutoResetStates[item.id] = .awaitingFinalCheck(retryAt: retryAt)
            logger.info("codex auto-reset deferred for \(item.id, privacy: .public) (\(reason, privacy: .public)); final check scheduled")

        case .skip(let item, let reason):
            codexAutoResetStates[item.id] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .skipped,
                message: "Skipped expiring reset (\(reason)).",
                timestamp: evalNow
            )
            logger.info("codex auto-reset skipped for \(item.id, privacy: .public): \(reason, privacy: .public)")

        case .claim(let item, let expiry, let previousAttempts, let wasFinalCheck):
            let requestID = UUID().uuidString
            let outcome = await CodexResetClaimService.shared.claimExpiring(
                creditID: item.id,
                leadTime: leadTime,
                redeemRequestID: requestID
            ) { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.codexAutoResetAuthGeneration == authGeneration
                        && self.settings.codexAutoUseExpiringReset
                        && self.settings.enabledProviders.contains(.codex)
                }
            }
            let finishedAt = Date()
            switch outcome {
            case .cancelled:
                logger.info("codex auto-reset aborted before POST for \(item.id, privacy: .public): settings changed")

            case .success:
                codexAutoResetStates[item.id] = .terminal
                codexAutoResetNotice = CodexAutoResetNotice(
                    kind: .claimed,
                    message: "Auto-used expiring reset credit.",
                    timestamp: finishedAt
                )
                logger.info("codex auto-reset claimed credit \(item.id, privacy: .public)")
                await refreshCodexSnapshot()

            case .nothingToReset:
                if !wasFinalCheck,
                   let retryAt = CodexAutoResetPolicy.finalCheckDate(expiry: expiry, now: finishedAt) {
                    codexAutoResetStates[item.id] = .awaitingFinalCheck(retryAt: retryAt)
                    logger.info("codex auto-reset got nothing_to_reset for \(item.id, privacy: .public); final check scheduled")
                } else {
                    codexAutoResetStates[item.id] = .terminal
                    codexAutoResetNotice = CodexAutoResetNotice(
                        kind: .skipped,
                        message: "Skipped expiring reset — nothing to reset.",
                        timestamp: finishedAt
                    )
                    logger.info("codex auto-reset skipped \(item.id, privacy: .public): nothing_to_reset")
                }
                await refreshCodexSnapshot()

            case .noCredit:
                codexAutoResetStates[item.id] = .terminal
                logger.info("codex auto-reset credit \(item.id, privacy: .public) no longer eligible")
                await refreshCodexSnapshot()

            case .authExpired:
                codexAutoResetStates[item.id] = .terminal
                codexAutoResetNotice = CodexAutoResetNotice(
                    kind: .failed,
                    message: "Auto-use failed — Codex sign-in expired.",
                    timestamp: finishedAt
                )
                logger.error("codex auto-reset failed: auth expired")

            case .failed(let message):
                let postWasAttempted = await CodexResetClaimService.shared.hasPendingClaim(
                    redeemRequestID: requestID
                )
                if postWasAttempted {
                    // Consume POST was attempted and its answer was lost — track
                    // reconciliation independently of the credit inventory.
                    codexPendingReconciliation = CodexPendingReconciliation(
                        creditID: item.id,
                        expiry: expiry,
                        redeemRequestID: requestID,
                        attempts: 1,
                        retryAt: finishedAt.addingTimeInterval(CodexAutoResetPolicy.retryDelay)
                    )
                    logger.error("codex auto-reset POST outcome uncertain for \(item.id, privacy: .public): \(message, privacy: .public); scheduling reconciliation")
                } else {
                    let nextAttempts = previousAttempts + 1
                    if nextAttempts < CodexAutoResetPolicy.maxRetryAttempts,
                       let retryAt = CodexAutoResetPolicy.nextRetryDate(expiry: expiry, now: finishedAt) {
                        codexAutoResetStates[item.id] = .awaitingPrePostRetry(
                            attempts: nextAttempts,
                            retryAt: retryAt
                        )
                        logger.error("codex auto-reset pre-POST attempt \(nextAttempts) failed: \(message, privacy: .public); retrying")
                    } else {
                        codexAutoResetStates[item.id] = .terminal
                        codexAutoResetNotice = CodexAutoResetNotice(
                            kind: .failed,
                            message: "Auto-use failed: \(message)",
                            timestamp: finishedAt
                        )
                        logger.error("codex auto-reset gave up after \(nextAttempts) pre-POST attempts: \(message, privacy: .public)")
                    }
                }
            }
        }
    }

    /// Reconciles an earlier consume POST whose HTTP response was lost.
    /// - When the credit is confirmed absent from inventory, replaying the
    ///   original `(creditID, redeemRequestID)` cannot spend a fresh credit and
    ///   proves via `already_redeemed` whether the earlier POST landed.
    /// - When the credit is confirmed still present, only replays if auto-use
    ///   remains authorized and the credit still qualifies; otherwise clears
    ///   the pending binding and reports an explicit uncertain-outcome notice.
    private func runPendingReconciliation(_ pending: CodexPendingReconciliation) async {
        let freshSnapshot = await refreshCodexSnapshot()
        let now = Date()
        guard let freshSnapshot, freshSnapshot.resetInventoryConfirmed else {
            await scheduleOrAbandonReconciliation(pending, now: now, reason: "could not confirm Codex reset inventory")
            return
        }

        let liveItem = freshSnapshot.resets?.items.first(where: { $0.id == pending.creditID })
        let outcome: CodexResetClaimService.Outcome

        if let liveItem {
            // Credit is still listed as available — only replay if auto-use is
            // still authorized and the credit still meets expiry & usage rules.
            let authGeneration = codexAutoResetAuthGeneration
            let leadTime = settings.codexAutoResetLeadTime.seconds
            let stillAuthorized = settings.codexAutoUseExpiringReset
                && settings.enabledProviders.contains(.codex)
                && (liveItem.expiry.map { $0 > now && $0.timeIntervalSince(now) <= leadTime + CodexAutoResetPolicy.timerJitterTolerance } ?? false)
                && CodexAutoResetPolicy.meetsUsageThreshold(
                    metrics: freshSnapshot.metrics,
                    minUsagePercent: settings.codexAutoResetMinUsage.rawValue
                )
            guard stillAuthorized else {
                await CodexResetClaimService.shared.clearPendingClaim(redeemRequestID: pending.redeemRequestID)
                codexPendingReconciliation = nil
                codexAutoResetStates[pending.creditID] = .terminal
                codexAutoResetNotice = CodexAutoResetNotice(
                    kind: .failed,
                    message: "Auto-use outcome uncertain after network error — check reset credits.",
                    timestamp: now
                )
                return
            }

            outcome = await CodexResetClaimService.shared.reconcilePendingClaim(
                redeemRequestID: pending.redeemRequestID
            ) { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.codexAutoResetAuthGeneration == authGeneration
                        && self.settings.codexAutoUseExpiringReset
                        && self.settings.enabledProviders.contains(.codex)
                }
            }
        } else {
            // Credit is confirmed absent from available inventory — replaying
            // the original idempotency key can only confirm `already_redeemed`
            // or `no_credit`, never spend a fresh credit.
            outcome = await CodexResetClaimService.shared.reconcilePendingClaim(
                redeemRequestID: pending.redeemRequestID,
                authorizeBeforePost: nil
            )
        }

        let finishedAt = Date()
        switch outcome {
        case .success:
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .claimed,
                message: "Auto-used expiring reset credit.",
                timestamp: finishedAt
            )
            logger.info("codex auto-reset reconciled as claimed for \(pending.creditID, privacy: .public)")
            await refreshCodexSnapshot()

        case .nothingToReset:
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .skipped,
                message: "Skipped expiring reset — nothing to reset.",
                timestamp: finishedAt
            )
            await refreshCodexSnapshot()

        case .noCredit:
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            logger.info("codex auto-reset reconciled as noCredit for \(pending.creditID, privacy: .public)")
            await refreshCodexSnapshot()

        case .cancelled:
            await CodexResetClaimService.shared.clearPendingClaim(redeemRequestID: pending.redeemRequestID)
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .failed,
                message: "Auto-use outcome uncertain after network error — check reset credits.",
                timestamp: finishedAt
            )

        case .authExpired:
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .failed,
                message: "Auto-use outcome uncertain — Codex sign-in expired.",
                timestamp: finishedAt
            )

        case .failed(let message):
            await scheduleOrAbandonReconciliation(pending, now: finishedAt, reason: message)
        }
    }

    private func scheduleOrAbandonReconciliation(
        _ pending: CodexPendingReconciliation,
        now: Date,
        reason: String
    ) async {
        let nextAttempts = pending.attempts + 1
        if nextAttempts < CodexAutoResetPolicy.maxRetryAttempts {
            codexPendingReconciliation = CodexPendingReconciliation(
                creditID: pending.creditID,
                expiry: pending.expiry,
                redeemRequestID: pending.redeemRequestID,
                attempts: nextAttempts,
                retryAt: now.addingTimeInterval(CodexAutoResetPolicy.retryDelay)
            )
            logger.error("codex auto-reset reconciliation attempt \(nextAttempts) failed: \(reason, privacy: .public); retrying")
        } else {
            await CodexResetClaimService.shared.clearPendingClaim(redeemRequestID: pending.redeemRequestID)
            codexPendingReconciliation = nil
            codexAutoResetStates[pending.creditID] = .terminal
            codexAutoResetNotice = CodexAutoResetNotice(
                kind: .failed,
                message: "Auto-use outcome uncertain after network error — check reset credits.",
                timestamp: now
            )
            logger.error("codex auto-reset reconciliation gave up after \(nextAttempts) attempts: \(reason, privacy: .public)")
        }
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
