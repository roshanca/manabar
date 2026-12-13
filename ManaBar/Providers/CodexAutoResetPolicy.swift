import Foundation

/// Per-credit tracking state for automatic pre-expiry claiming.
enum CodexAutoResetCreditState: Sendable, Equatable {
    /// Credit has reached a final state (claimed, permanently skipped, gone,
    /// or retries exhausted) and should not be touched again.
    case terminal
    /// Skipped early (usage below threshold or server returned nothing_to_reset);
    /// allow one last re-check closer to expiry in case usage increases in time.
    case awaitingFinalCheck(retryAt: Date)
    /// Usage or credit-detail refresh failed transiently while this credit was due.
    case awaitingFetchRetry(attempts: Int, retryAt: Date)
    /// Claim failed transiently before POST (e.g. during token/list lookup);
    /// no ambiguous POST was sent.
    case awaitingPrePostRetry(attempts: Int, retryAt: Date)
}

/// Tracks an ambiguous consume POST whose HTTP response was lost. Kept
/// independently of the available credit inventory so reconciliation still
/// runs even if the consumed credit vanishes from subsequent refreshes.
struct CodexPendingReconciliation: Sendable, Equatable {
    let creditID: String
    let expiry: Date
    let redeemRequestID: String
    let attempts: Int
    let retryAt: Date
}

/// Pure decision produced by `CodexAutoResetPolicy.evaluate`.
enum CodexAutoResetDecision: Sendable, Equatable {
    /// No credit is due for evaluation right now.
    case none
    /// Expiring credit meets usage criteria and should be claimed now.
    case claim(item: ResetCredits.Item, expiry: Date, previousAttempts: Int, wasFinalCheck: Bool)
    /// Usage is currently below threshold, but enough time remains for one
    /// final re-check shortly before expiry.
    case deferForFinalCheck(item: ResetCredits.Item, retryAt: Date, reason: String)
    /// Usage is below threshold and no further check should be made.
    case skip(item: ResetCredits.Item, reason: String)
}

/// Outcome of recording a transient usage/detail fetch failure across due credits.
struct CodexFetchFailureResult: Sendable, Equatable {
    let updatedStates: [String: CodexAutoResetCreditState]
    let exhaustedCreditIDs: [String]
}

/// Pure scheduling and evaluation logic for automatically using expiring Codex
/// reset credits. Isolated from I/O and SwiftUI so every branch is deterministic
/// and testable.
enum CodexAutoResetPolicy {
    /// Final re-check offset before expiry when an earlier check skipped.
    static let finalCheckLeadTime: TimeInterval = 45
    /// Minimum remaining lifetime needed to schedule a final re-check.
    static let minimumRemainingForFinalCheck: TimeInterval = 60
    /// Delay between bounded retries after transient transport failures.
    static let retryDelay: TimeInterval = 20
    /// Total attempts (initial + retries) per expiring credit or reconciliation.
    static let maxRetryAttempts = 3
    /// Minimum remaining time needed for a pre-expiry retry to still land before expiry.
    static let minimumRemainingForRetry: TimeInterval = 10
    /// Small tolerance so sub-second timer jitter does not defer a due check.
    static let timerJitterTolerance: TimeInterval = 1

    /// Earliest future (or immediate) timestamp at which the scheduler should
    /// wake up. While an ambiguous POST awaits reconciliation, ordinary
    /// scheduling pauses so the pending claim can never be bypassed or
    /// overwritten with a fresh idempotency key.
    static func nextCheckDate(
        items: [ResetCredits.Item],
        leadTime: TimeInterval,
        creditStates: [String: CodexAutoResetCreditState],
        pendingReconciliation: CodexPendingReconciliation? = nil,
        autoUseEnabled: Bool = true,
        now: Date
    ) -> Date? {
        if let pending = pendingReconciliation {
            return pending.retryAt
        }
        guard autoUseEnabled else { return nil }

        var earliest: Date?
        for item in items {
            guard let expiry = item.expiry, expiry > now else { continue }
            guard let candidate = scheduledDate(
                for: item,
                expiry: expiry,
                leadTime: leadTime,
                state: creditStates[item.id]
            ) else { continue }
            if let current = earliest {
                if candidate < current { earliest = candidate }
            } else {
                earliest = candidate
            }
        }
        return earliest
    }

    /// Updates retry budgets per due credit after a transient usage or
    /// credit-detail fetch failure. Only retires credits whose own retry budget
    /// or remaining lifetime is exhausted so one near-expired credit never
    /// suppresses another eligible credit.
    static func recordFetchFailure(
        items: [ResetCredits.Item],
        leadTime: TimeInterval,
        creditStates: [String: CodexAutoResetCreditState],
        now: Date
    ) -> CodexFetchFailureResult {
        var updated = creditStates
        var exhausted: [String] = []

        for item in items {
            guard let expiry = item.expiry, expiry > now else { continue }
            let state = creditStates[item.id]
            guard let scheduled = scheduledDate(
                for: item,
                expiry: expiry,
                leadTime: leadTime,
                state: state
            ), now.addingTimeInterval(timerJitterTolerance) >= scheduled else {
                continue
            }

            let previousAttempts: Int
            if case .awaitingFetchRetry(let attempts, _) = state {
                previousAttempts = attempts
            } else {
                previousAttempts = 0
            }
            let nextAttempts = previousAttempts + 1
            if nextAttempts < maxRetryAttempts,
               let retryAt = nextRetryDate(expiry: expiry, now: now) {
                updated[item.id] = .awaitingFetchRetry(attempts: nextAttempts, retryAt: retryAt)
            } else {
                updated[item.id] = .terminal
                exhausted.append(item.id)
            }
        }

        return CodexFetchFailureResult(updatedStates: updated, exhaustedCreditIDs: exhausted)
    }

    /// Evaluates a confirmed fresh Codex snapshot against the configured lead
    /// time and minimum usage threshold, deciding whether to claim, defer, or skip.
    /// Returns `.none` while an ambiguous POST reconciliation is unresolved or
    /// when reset-credit inventory is not confirmed.
    static func evaluate(
        snapshot: ProviderSnapshot,
        leadTime: TimeInterval,
        minUsagePercent: Int,
        creditStates: [String: CodexAutoResetCreditState],
        pendingReconciliation: CodexPendingReconciliation? = nil,
        now: Date
    ) -> CodexAutoResetDecision {
        guard pendingReconciliation == nil,
              snapshot.resetInventoryConfirmed,
              let resets = snapshot.resets,
              resets.detailsLoaded,
              !resets.items.isEmpty else {
            return .none
        }

        // Pick the earliest unexpired credit whose check/retry window is due now.
        var dueItem: ResetCredits.Item?
        var dueExpiry: Date?
        var dueState: CodexAutoResetCreditState?

        for item in resets.items {
            guard let expiry = item.expiry, expiry > now else { continue }
            let state = creditStates[item.id]
            guard let scheduled = scheduledDate(
                for: item,
                expiry: expiry,
                leadTime: leadTime,
                state: state
            ), now.addingTimeInterval(timerJitterTolerance) >= scheduled else {
                continue
            }
            dueItem = item
            dueExpiry = expiry
            dueState = state
            break
        }

        guard let item = dueItem, let expiry = dueExpiry else {
            return .none
        }

        let wasFinalCheck: Bool
        let previousAttempts: Int
        switch dueState {
        case .awaitingFinalCheck:
            wasFinalCheck = true
            previousAttempts = 0
        case .awaitingPrePostRetry(let attempts, _):
            wasFinalCheck = false
            previousAttempts = attempts
        case .awaitingFetchRetry, nil, .terminal:
            wasFinalCheck = false
            previousAttempts = 0
        }

        return evaluateUsage(
            metrics: snapshot.metrics,
            item: item,
            expiry: expiry,
            minUsagePercent: minUsagePercent,
            previousAttempts: previousAttempts,
            wasFinalCheck: wasFinalCheck,
            now: now
        )
    }

    /// Evaluates whether a specific credit still qualifies for automatic
    /// consumption based on the current snapshot metrics and threshold.
    static func meetsUsageThreshold(
        metrics: [QuotaMetric],
        minUsagePercent: Int
    ) -> Bool {
        let maxUsedRatio = metrics.map(\.usedRatio).max() ?? 0
        if minUsagePercent <= 0 {
            return maxUsedRatio > 0
        }
        return (maxUsedRatio * 100) + 1e-6 >= Double(minUsagePercent)
    }

    private static func evaluateUsage(
        metrics: [QuotaMetric],
        item: ResetCredits.Item,
        expiry: Date,
        minUsagePercent: Int,
        previousAttempts: Int,
        wasFinalCheck: Bool,
        now: Date
    ) -> CodexAutoResetDecision {
        let maxUsedRatio = metrics.map(\.usedRatio).max() ?? 0
        guard meetsUsageThreshold(metrics: metrics, minUsagePercent: minUsagePercent) else {
            let reason: String
            if maxUsedRatio <= 0 {
                reason = "0% usage"
            } else {
                let pct = Int((maxUsedRatio * 100).rounded())
                reason = "\(pct)% used (below \(minUsagePercent)%)"
            }
            if !wasFinalCheck, let checkAt = finalCheckDate(expiry: expiry, now: now) {
                return .deferForFinalCheck(item: item, retryAt: checkAt, reason: reason)
            }
            return .skip(item: item, reason: reason)
        }

        return .claim(
            item: item,
            expiry: expiry,
            previousAttempts: previousAttempts,
            wasFinalCheck: wasFinalCheck
        )
    }

    private static func scheduledDate(
        for item: ResetCredits.Item,
        expiry: Date,
        leadTime: TimeInterval,
        state: CodexAutoResetCreditState?
    ) -> Date? {
        switch state {
        case .terminal:
            return nil
        case .awaitingFinalCheck(let retryAt):
            return retryAt < expiry ? retryAt : nil
        case .awaitingFetchRetry(_, let retryAt):
            return retryAt < expiry ? retryAt : nil
        case .awaitingPrePostRetry(_, let retryAt):
            return retryAt < expiry ? retryAt : nil
        case nil:
            return expiry.addingTimeInterval(-leadTime)
        }
    }

    /// Computes the one-time final re-check timestamp shortly before expiry,
    /// or `nil` when too little time remains.
    static func finalCheckDate(expiry: Date, now: Date) -> Date? {
        let remaining = expiry.timeIntervalSince(now)
        guard remaining > minimumRemainingForFinalCheck else { return nil }
        let target = expiry.addingTimeInterval(-finalCheckLeadTime)
        return target > now ? target : nil
    }

    /// Computes the next retry timestamp after a transient failure, or `nil`
    /// if the retry would land too close to (or past) expiry.
    static func nextRetryDate(expiry: Date, now: Date) -> Date? {
        let target = now.addingTimeInterval(retryDelay)
        guard expiry.timeIntervalSince(target) >= minimumRemainingForRetry else {
            return nil
        }
        return target
    }
}
