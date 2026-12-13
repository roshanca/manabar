import Foundation
import Testing
@testable import ManaBar

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}

private func makeSnapshot(
    sessionUsed: Double,
    weeklyUsed: Double,
    items: [ResetCredits.Item],
    usableNow: Int? = 1,
    detailsLoaded: Bool = true,
    resetInventoryConfirmed: Bool = true
) -> ProviderSnapshot {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    return ProviderSnapshot(
        providerID: .codex,
        planName: "Pro 20x",
        metrics: [
            QuotaMetric(
                id: "codex.18000",
                kind: .session,
                title: "5h limit",
                usedRatio: sessionUsed,
                resetDate: now.addingTimeInterval(3600),
                windowSeconds: 18_000
            ),
            QuotaMetric(
                id: "codex.604800",
                kind: .weekly,
                title: "Weekly limit",
                usedRatio: weeklyUsed,
                resetDate: now.addingTimeInterval(86_400),
                windowSeconds: 604_800
            ),
        ],
        extras: [],
        fetchedAt: now,
        resets: ResetCredits(
            count: max(items.count, detailsLoaded ? 0 : 1),
            usableNow: usableNow,
            expiries: items.compactMap(\.expiry),
            items: items,
            detailsLoaded: detailsLoaded
        ),
        resetInventoryConfirmed: resetInventoryConfirmed
    )
}

@Suite("Codex auto-reset policy & claim service")
struct CodexAutoResetTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let lead: TimeInterval = 180

    // MARK: - Scheduling & policy

    @Test("Pending reconciliation blocks ordinary scheduling and evaluation so it can never be bypassed or overwritten")
    func pendingReconciliationSerializesSchedulingAndEvaluation() {
        let c1 = ResetCredits.Item(id: "c1", expiry: now.addingTimeInterval(150))
        let c2 = ResetCredits.Item(id: "c2", expiry: now.addingTimeInterval(120))
        let pending = CodexPendingReconciliation(
            creditID: "c1",
            expiry: now.addingTimeInterval(150),
            redeemRequestID: "req-original",
            attempts: 1,
            retryAt: now.addingTimeInterval(20)
        )

        // Even though c1 and c2 are already inside the 3m trigger window (fireDate <= now),
        // nextCheckDate must return ONLY pending.retryAt.
        let next = CodexAutoResetPolicy.nextCheckDate(
            items: [c1, c2],
            leadTime: lead,
            creditStates: [:],
            pendingReconciliation: pending,
            autoUseEnabled: true,
            now: now
        )
        #expect(next == now.addingTimeInterval(20))

        // Ordinary evaluation must also refuse to pick any credit while reconciliation is pending.
        let snapshot = makeSnapshot(sessionUsed: 0.8, weeklyUsed: 0.5, items: [c1, c2])
        let decision = CodexAutoResetPolicy.evaluate(
            snapshot: snapshot,
            leadTime: lead,
            minUsagePercent: 0,
            creditStates: [:],
            pendingReconciliation: pending,
            now: now
        )
        #expect(decision == .none)
    }

    @Test("Pending reconciliation still schedules when inventory is empty and auto-use is disabled")
    func pendingReconciliationSchedulesWhenDisabledAndEmpty() {
        let pending = CodexPendingReconciliation(
            creditID: "c1",
            expiry: now.addingTimeInterval(-5),
            redeemRequestID: "req-1",
            attempts: 1,
            retryAt: now.addingTimeInterval(20)
        )
        let next = CodexAutoResetPolicy.nextCheckDate(
            items: [],
            leadTime: lead,
            creditStates: [:],
            pendingReconciliation: pending,
            autoUseEnabled: false,
            now: now
        )
        #expect(next == now.addingTimeInterval(20))
    }

    @Test("Incomplete or unconfirmed inventory never triggers evaluation")
    func unconfirmedInventoryNeverEvaluates() {
        let c1 = ResetCredits.Item(id: "c1", expiry: now.addingTimeInterval(120))
        let unconfirmed = makeSnapshot(
            sessionUsed: 0.9,
            weeklyUsed: 0.5,
            items: [c1],
            detailsLoaded: true,
            resetInventoryConfirmed: false
        )
        let decision1 = CodexAutoResetPolicy.evaluate(
            snapshot: unconfirmed,
            leadTime: lead,
            minUsagePercent: 0,
            creditStates: [:],
            now: now
        )
        #expect(decision1 == .none)

        let partial = makeSnapshot(
            sessionUsed: 0.9,
            weeklyUsed: 0.5,
            items: [],
            detailsLoaded: false,
            resetInventoryConfirmed: false
        )
        let decision2 = CodexAutoResetPolicy.evaluate(
            snapshot: partial,
            leadTime: lead,
            minUsagePercent: 0,
            creditStates: [:],
            now: now
        )
        #expect(decision2 == .none)
    }

    @Test("Per-credit fetch failure retires near-expired credit without suppressing other eligible credits")
    func perCreditFetchFailureIsolation() {
        let a = ResetCredits.Item(id: "A", expiry: now.addingTimeInterval(20))
        let b = ResetCredits.Item(id: "B", expiry: now.addingTimeInterval(150))
        let c = ResetCredits.Item(id: "C", expiry: now.addingTimeInterval(600))

        let result = CodexAutoResetPolicy.recordFetchFailure(
            items: [a, b, c],
            leadTime: lead,
            creditStates: [:],
            now: now
        )
        #expect(result.exhaustedCreditIDs == ["A"])
        #expect(result.updatedStates["A"] == .terminal)
        #expect(result.updatedStates["B"] == .awaitingFetchRetry(attempts: 1, retryAt: now.addingTimeInterval(20)))
        #expect(result.updatedStates["C"] == nil)

        let next = CodexAutoResetPolicy.nextCheckDate(
            items: [a, b, c],
            leadTime: lead,
            creditStates: result.updatedStates,
            now: now
        )
        #expect(next == now.addingTimeInterval(20))
    }

    @Test("0% usage defers to T-45s final check, then skips or claims if usage increased")
    func finalCheckDeferralAndSkipOrClaim() {
        let expiry = now.addingTimeInterval(150)
        let c1 = ResetCredits.Item(id: "c1", expiry: expiry)

        let zeroSnap = makeSnapshot(sessionUsed: 0, weeklyUsed: 0, items: [c1], usableNow: 0)
        let deferred = CodexAutoResetPolicy.evaluate(
            snapshot: zeroSnap,
            leadTime: lead,
            minUsagePercent: 0,
            creditStates: [:],
            now: now
        )
        #expect(deferred == .deferForFinalCheck(item: c1, retryAt: expiry.addingTimeInterval(-45), reason: "0% usage"))

        let finalNow = expiry.addingTimeInterval(-45)
        let skipped = CodexAutoResetPolicy.evaluate(
            snapshot: zeroSnap,
            leadTime: lead,
            minUsagePercent: 0,
            creditStates: ["c1": .awaitingFinalCheck(retryAt: finalNow)],
            now: finalNow
        )
        #expect(skipped == .skip(item: c1, reason: "0% usage"))

        let activeSnap = makeSnapshot(sessionUsed: 0.15, weeklyUsed: 0, items: [c1])
        let claimed = CodexAutoResetPolicy.evaluate(
            snapshot: activeSnap,
            leadTime: lead,
            minUsagePercent: 10,
            creditStates: ["c1": .awaitingFinalCheck(retryAt: finalNow)],
            now: finalNow
        )
        #expect(claimed == .claim(item: c1, expiry: expiry, previousAttempts: 0, wasFinalCheck: true))
    }

    // MARK: - CodexResetClaimService safety & auth-retry tests

    @Test("Disabling auto-use during 401 token refresh aborts retry consume POST")
    func disableDuringAuthRetryCancelsBeforeSecondPost() async {
        let authorized = LockedBox(true)
        let consumeCalls = LockedBox(0)
        let futureExpiry = ISO8601DateFormatter().string(from: Date().addingTimeInterval(120))
        let listJSON = Data(#"{"credits":[{"id":"c1","status":"available","expires_at":"\#(futureExpiry)"}]}"#.utf8)
        let okJSON = Data(#"{"code":"reset"}"#.utf8)

        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { forceRefresh in
                if forceRefresh {
                    // Simulate user disabling auto-use while token refresh is in flight.
                    authorized.withLock { $0 = false }
                }
                return CodexCredentialStore.Tokens(accessToken: forceRefresh ? "fresh" : "stale", accountId: "acct")
            },
            send: { request in
                let url = request.url!
                if url.path.hasSuffix("/consume") {
                    let attempt = consumeCalls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if attempt == 1 {
                        throw HTTPError.badStatus(401)
                    }
                    return (okJSON, makeHTTPResponse(url: url, statusCode: 200))
                }
                return (listJSON, makeHTTPResponse(url: url, statusCode: 200))
            }
        ))

        let outcome = await service.claimExpiring(
            creditID: "c1",
            leadTime: 180,
            redeemRequestID: "req-auth-retry"
        ) {
            authorized.withLock { $0 }
        }

        #expect(outcome == .cancelled)
        #expect(consumeCalls.withLock { $0 } == 1)
        #expect(await service.hasPendingClaim(redeemRequestID: "req-auth-retry") == false)
    }

    @Test("claimExpiring fails closed when expires_at is missing or outside leadTime")
    func claimExpiringFailsClosedOnMissingOrExtendedExpiry() async {
        let consumeCalls = LockedBox(0)
        let farFuture = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let listJSON = Data(#"{"credits":[{"id":"c-null","status":"available","expires_at":null},{"id":"c-far","status":"available","expires_at":"\#(farFuture)"}]}"#.utf8)

        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { _ in CodexCredentialStore.Tokens(accessToken: "tok", accountId: nil) },
            send: { request in
                let url = request.url!
                if url.path.hasSuffix("/consume") {
                    consumeCalls.withLock { $0 += 1 }
                }
                return (listJSON, makeHTTPResponse(url: url, statusCode: 200))
            }
        ))

        let nullOutcome = await service.claimExpiring(creditID: "c-null", leadTime: 180, redeemRequestID: "req-null")
        let farOutcome = await service.claimExpiring(creditID: "c-far", leadTime: 180, redeemRequestID: "req-far")

        #expect(nullOutcome == .noCredit)
        #expect(farOutcome == .noCredit)
        #expect(consumeCalls.withLock { $0 } == 0)
    }

    @Test("Manual targeted claim never falls back to another credit when target vanished")
    func manualTargetedClaimNeverSpendsDifferentCredit() async {
        let consumeCalls = LockedBox(0)
        let farFuture = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))
        let listJSON = Data(#"{"credits":[{"id":"c-other","status":"available","expires_at":"\#(farFuture)"}]}"#.utf8)

        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { _ in CodexCredentialStore.Tokens(accessToken: "tok", accountId: nil) },
            send: { request in
                let url = request.url!
                if url.path.hasSuffix("/consume") {
                    consumeCalls.withLock { $0 += 1 }
                }
                return (listJSON, makeHTTPResponse(url: url, statusCode: 200))
            }
        ))

        let outcome = await service.claim(creditID: "c-gone", redeemRequestID: "req-manual")
        #expect(outcome == .noCredit)
        #expect(consumeCalls.withLock { $0 } == 0)
    }

    @Test("List response missing credits key fails as transient instead of returning empty inventory")
    func listResponseMissingCreditsFieldFails() async {
        let missingCreditsJSON = Data(#"{"available_count":1}"#.utf8)
        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { _ in CodexCredentialStore.Tokens(accessToken: "tok", accountId: nil) },
            send: { request in
                (missingCreditsJSON, makeHTTPResponse(url: request.url!, statusCode: 200))
            }
        ))

        let outcome = await service.claimExpiring(creditID: "c1", leadTime: 180, redeemRequestID: "req-missing")
        if case .failed = outcome {
            #expect(await service.hasPendingClaim(redeemRequestID: "req-missing") == false)
        } else {
            Issue.record("Expected .failed for missing credits key, got \(outcome)")
        }
    }

    @Test("Ambiguous consume POST retains binding and reconciles via already_redeemed")
    func ambiguousPostReconcilesWithSameIdempotencyKey() async {
        let consumeBodies = LockedBox<[[String: String]]>([])
        let futureExpiry = ISO8601DateFormatter().string(from: Date().addingTimeInterval(120))
        let listJSON = Data(#"{"credits":[{"id":"c1","status":"available","expires_at":"\#(futureExpiry)"}]}"#.utf8)
        let alreadyJSON = Data(#"{"code":"already_redeemed"}"#.utf8)

        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { _ in CodexCredentialStore.Tokens(accessToken: "tok", accountId: nil) },
            send: { request in
                let url = request.url!
                if url.path.hasSuffix("/consume") {
                    let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]) ?? [:]
                    let attempt = consumeBodies.withLock { list -> Int in
                        list.append(body)
                        return list.count
                    }
                    if attempt == 1 {
                        throw URLError(.timedOut)
                    }
                    return (alreadyJSON, makeHTTPResponse(url: url, statusCode: 200))
                }
                return (listJSON, makeHTTPResponse(url: url, statusCode: 200))
            }
        ))

        let first = await service.claimExpiring(creditID: "c1", leadTime: 180, redeemRequestID: "req-reconcile")
        if case .failed = first {
            // Expected transport failure
        } else {
            Issue.record("Expected .failed on timeout, got \(first)")
        }
        #expect(await service.hasPendingClaim(redeemRequestID: "req-reconcile") == true)

        let reconciled = await service.reconcilePendingClaim(redeemRequestID: "req-reconcile")
        #expect(reconciled == .success)
        #expect(await service.hasPendingClaim(redeemRequestID: "req-reconcile") == false)

        let recorded = consumeBodies.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0] == ["credit_id": "c1", "redeem_request_id": "req-reconcile"])
        #expect(recorded[1] == ["credit_id": "c1", "redeem_request_id": "req-reconcile"])
    }

    // MARK: - CodexProvider inventory completeness (P1 & P2)

    private func decodeCredits(_ json: String) throws -> [CodexResetClaimService.Credit] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([CodexResetClaimService.Credit].self, from: Data(json.utf8))
    }

    @Test("Partial inventory where earliest credit lacks ID clears items and stays unconfirmed (P1)")
    func partialInventoryMissingEarliestIDCannotBindLaterCredit() throws {
        let earlier = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let later = ISO8601DateFormatter().string(from: now.addingTimeInterval(86_400 * 7))
        let credits = try decodeCredits("""
        [
          {"id": null, "status": "available", "expires_at": "\(earlier)"},
          {"id": "c-later", "status": "available", "expires_at": "\(later)"}
        ]
        """)

        let built = CodexProvider.buildResetInventory(available: 2, usableNow: 1, credits: credits)
        #expect(built.confirmed == false)
        #expect(built.resets.detailsLoaded == false)
        #expect(built.resets.expiries.count == 2)
        #expect(built.resets.items.isEmpty)
    }

    @Test("Duplicate or empty credit IDs cannot confirm inventory completeness (P2)")
    func duplicateOrEmptyCreditIDsStayUnconfirmed() throws {
        let t1 = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let t2 = ISO8601DateFormatter().string(from: now.addingTimeInterval(7200))

        let duplicateCredits = try decodeCredits("""
        [
          {"id": "B", "status": "available", "expires_at": "\(t1)"},
          {"id": "B", "status": "available", "expires_at": "\(t2)"}
        ]
        """)
        let dupBuilt = CodexProvider.buildResetInventory(available: 2, usableNow: 1, credits: duplicateCredits)
        #expect(dupBuilt.confirmed == false)
        #expect(dupBuilt.resets.detailsLoaded == false)
        #expect(dupBuilt.resets.items.isEmpty)

        let emptyIDCredits = try decodeCredits("""
        [
          {"id": "", "status": "available", "expires_at": "\(t1)"},
          {"id": "B", "status": "available", "expires_at": "\(t2)"}
        ]
        """)
        let emptyBuilt = CodexProvider.buildResetInventory(available: 2, usableNow: 1, credits: emptyIDCredits)
        #expect(emptyBuilt.confirmed == false)
        #expect(emptyBuilt.resets.detailsLoaded == false)
        #expect(emptyBuilt.resets.items.isEmpty)

        let validCredits = try decodeCredits("""
        [
          {"id": "A", "status": "available", "expires_at": "\(t1)"},
          {"id": "B", "status": "available", "expires_at": "\(t2)"}
        ]
        """)
        let validBuilt = CodexProvider.buildResetInventory(available: 2, usableNow: 1, credits: validCredits)
        #expect(validBuilt.confirmed == true)
        #expect(validBuilt.resets.detailsLoaded == true)
        #expect(validBuilt.resets.items.map(\.id) == ["A", "B"])
    }

    @Test("Failed claim binding on credit A can never be reused to spend A when confirming credit B (Round 4 P1)")
    func failedClaimBindingCannotBypassDifferentTargetCredit() async {
        let consumeBodies = LockedBox<[[String: String]]>([])
        let t1 = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let t2 = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7200))
        let listJSON = Data("""
        {"credits":[
          {"id":"A","status":"available","expires_at":"\(t1)"},
          {"id":"B","status":"available","expires_at":"\(t2)"}
        ]}
        """.utf8)
        let okJSON = Data(#"{"code":"reset"}"#.utf8)

        let service = CodexResetClaimService(dependencies: .init(
            validTokens: { _ in CodexCredentialStore.Tokens(accessToken: "tok", accountId: nil) },
            send: { request in
                let url = request.url!
                if url.path.hasSuffix("/consume") {
                    let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]) ?? [:]
                    let attempt = consumeBodies.withLock { list -> Int in
                        list.append(body)
                        return list.count
                    }
                    if attempt == 1 {
                        throw URLError(.timedOut)
                    }
                    return (okJSON, makeHTTPResponse(url: url, statusCode: 200))
                }
                return (listJSON, makeHTTPResponse(url: url, statusCode: 200))
            }
        ))

        // 1. Claim A fails ambiguously; binding ("req-A" -> "A") stays cached for Try again.
        let firstOutcome = await service.claim(creditID: "A", redeemRequestID: "req-A")
        if case .failed = firstOutcome {
            #expect(await service.hasPendingClaim(redeemRequestID: "req-A") == true)
        } else {
            Issue.record("Expected .failed on timeout, got \(firstOutcome)")
        }

        // 2. Even if a caller mistakenly reuses "req-A" while explicitly targeting "B",
        //    the service must fail closed instead of substituting cached credit A.
        let mismatched = await service.claim(creditID: "B", redeemRequestID: "req-A")
        #expect(mismatched == .noCredit)
        #expect(consumeBodies.withLock { $0.count } == 1)

        // 3. Clearing the dismissed binding and confirming B with a fresh request ID spends B only.
        await service.clearPendingClaim(redeemRequestID: "req-A")
        let freshOutcome = await service.claim(creditID: "B", redeemRequestID: "req-B")
        #expect(freshOutcome == .success)

        let recorded = consumeBodies.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0] == ["credit_id": "A", "redeem_request_id": "req-A"])
        #expect(recorded[1] == ["credit_id": "B", "redeem_request_id": "req-B"])
    }
}
